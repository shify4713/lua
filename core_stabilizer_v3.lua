local component = require("component")
local event = require("event")
local computer = require("computer")
local unicode = require("unicode")
local term = require("term")
local keyboard = require("keyboard")
local filesystem = require("filesystem")
local serialization = require("serialization")
local gpu = component.gpu

--------------------------------------------------------------------------------
-- [КОНФИГУРАЦИЯ И ВЕРСИЯ]
--------------------------------------------------------------------------------
local VERSION = "v3.0"
local CONFIG_PATH = "/etc/core_stabilizer.cfg"

local DEFAULT_CFG = {
  targetEnergy   = 1000 * 10^9,   -- Цель: 1 T RF
  maxFlow        = 30 * 10^6,     -- МАКС. ВЫХОД ГЕЙТА: 30M RF/t (жёсткий лимит)
  minFlow        = 0,             -- МИН. выход гейта: 0 RF/t
  maxRamp        = 1 * 10^6,      -- Макс. изменение гейта за 1 цикл (анти-скачок)
  settleTime     = 120,           -- Время возврата к цели (сек) — плавность
  response       = 0.30,          -- Коэффициент реакции (0.10..0.80)
  deadband       = 500 * 10^6,    -- Мёртвая зона вокруг цели (500M RF)
  emaAlpha       = 0.25,          -- Сглаживание потока dE/dt (0.10..0.60)
  interval       = 1.0,           -- Интервал расчёта (сек)
  minDeltaSend   = 1000,          -- Мин. изменение для отправки в гейт (анти-спам)
  safetyCutoffPct = 5.0,          -- Аварийный стоп гейта при заряде < X% от цели (0 = выкл)

  -- Шаги кнопок цели (Target Energy)
  btnStep        = 1 * 10^9,      -- 1 B
  btnStepCtrl    = 10 * 10^9,     -- 10 B
  btnStepShift   = 100 * 10^9,    -- 100 B
}

local function copyTable(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

local CFG = copyTable(DEFAULT_CFG)

local function loadConfig()
  if not filesystem.exists(CONFIG_PATH) then return end
  local f = io.open(CONFIG_PATH, "r")
  if not f then return end
  local raw = f:read("*a")
  f:close()
  local ok, data = pcall(serialization.unserialize, raw)
  if ok and type(data) == "table" then
    for k, v in pairs(DEFAULT_CFG) do
      if type(data[k]) == type(v) then
        CFG[k] = data[k]
      end
    end
  end
end

local function saveConfig()
  local ok, err = pcall(function()
    local f = io.open(CONFIG_PATH, "w")
    if f then
      f:write(serialization.serialize(CFG))
      f:close()
    end
  end)
  return ok, err
end

loadConfig()

--------------------------------------------------------------------------------
-- [ПАЛИТРА — DARK CYBER / INDUSTRIAL NEON]
--------------------------------------------------------------------------------
local C = {
  bg        = 0x0B0F14, -- Глубокий графит
  panel     = 0x131922, -- Фон карточек
  panelAlt  = 0x19212C, -- Вторичный фон
  header    = 0x1D2838, -- Шапка панелей
  border    = 0x2B3A4E, -- Рамки
  text      = 0xE6EDF3, -- Основной текст
  muted     = 0x7D8B9D, -- Подписи
  accent    = 0x00D4FF, -- Неоновый циан
  accentDim = 0x005B73, -- Тёмный циан
  good      = 0x2ECC71, -- Изумрудный
  goodDim   = 0x14452B, -- Тёмно-зелёный
  warn      = 0xF5A623, -- Янтарный
  warnDim   = 0x4D3408, -- Тёмно-янтарный
  bad       = 0xFF4D5A, -- Кримсон
  badDim    = 0x4D1318, -- Тёмно-красный
  btn       = 0x243040, -- Кнопка
  btnHot    = 0x324359, -- Подсвеченная кнопка
  btnAccent = 0x0077A8, -- Акцентная кнопка
  barBg     = 0x0D1218, -- Фон прогресс-бара
  zeroLine  = 0x2C3847, -- Ось нуля на графике
  white     = 0xFFFFFF,
  black     = 0x0A0D10,
}

--------------------------------------------------------------------------------
-- [ПРОВЕРКА КОМПОНЕНТОВ]
--------------------------------------------------------------------------------
if not component.isAvailable("draconic_rf_storage") then
  print("ОШИБКА: Нет ядра (draconic_rf_storage)!")
  os.exit(1)
end
if not component.isAvailable("flux_gate") then
  print("ОШИБКА: Нет гейта (flux_gate)!")
  os.exit(1)
end

local rfStorage = component.draconic_rf_storage
local fluxGate  = component.flux_gate

local function getGateSetpoint()
  if fluxGate.getSignalLowFlow then
    local ok, val = pcall(fluxGate.getSignalLowFlow)
    if ok and type(val) == "number" then return val end
  end
  local ok, val = pcall(fluxGate.getFlow)
  if ok and type(val) == "number" then return val end
  return 0
end

local function getGateActualFlow()
  local ok, val = pcall(fluxGate.getFlow)
  if ok and type(val) == "number" then return val end
  return 0
end

local function setGateFlow(val)
  val = math.floor(val + 0.5)
  if val < 0 then val = 0 end
  if fluxGate.setSignalLowFlow then
    pcall(fluxGate.setSignalLowFlow, val)
  elseif fluxGate.setFlowOverride then
    pcall(fluxGate.setFlowOverride, val)
  end
end

local maxCoreCapacity = rfStorage.getMaxEnergyStored()
if CFG.targetEnergy > maxCoreCapacity then
  CFG.targetEnergy = math.floor(maxCoreCapacity * 0.5)
end

--------------------------------------------------------------------------------
-- [СОСТОЯНИЕ ПРИЛОЖЕНИЯ]
--------------------------------------------------------------------------------
local W, H = gpu.maxResolution()
gpu.setResolution(W, H)

local running = true
local paused = false
local viewMode = "main" -- "main" | "settings"
local buttons = {}
local lastSavedMsg = ""
local lastSavedUntil = 0

-- Сетка интерфейса
local M = 2
local topBarH = 1
local panelY = topBarH + 2
local panelH = 10
local totalW = W - (M * 3)
local panelW = math.floor(totalW / 2)
local x1 = M
local x2 = x1 + panelW + M
local panelW2 = W - x2 - M

local graphX = M
local graphY = panelY + panelH + 1
local graphW = W - (M * 2)
local footerY = H - 1
local graphH = footerY - graphY - 2
if graphH < 4 then graphH = 4 end

local energyHistory = {}
for i = 1, graphW do energyHistory[i] = 0 end

-- Переменные стабилизатора
local setFlow = math.max(CFG.minFlow, math.min(CFG.maxFlow, getGateSetpoint()))
local lastSentFlow = -1
local emaDiff = nil -- Инициализируется первым реальным измерением (без рывка с 0!)
local statusText = "ИНИЦИАЛИЗАЦИЯ"
local statusFg = C.text
local statusBg = C.header
local safetyTriggered = false

--------------------------------------------------------------------------------
-- [УТИЛИТЫ ФОРМАТИРОВАНИЯ И МАТЕМАТИКИ]
--------------------------------------------------------------------------------
local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function fmt(num)
  local a = math.abs(num)
  local sign = num < 0 and "-" or ""
  if a >= 10^12 then return string.format("%s%.3f T", sign, a / 10^12)
  elseif a >= 10^9 then return string.format("%s%.3f B", sign, a / 10^9)
  elseif a >= 10^6 then return string.format("%s%.2f M", sign, a / 10^6)
  elseif a >= 10^3 then return string.format("%s%.1f K", sign, a / 10^3)
  else return string.format("%s%d", sign, math.floor(a + 0.5)) end
end

local function padRight(str, w)
  local len = unicode.len(str)
  if len >= w then return unicode.sub(str, 1, w) end
  return str .. string.rep(" ", w - len)
end

local function padLeft(str, w)
  local len = unicode.len(str)
  if len >= w then return unicode.sub(str, 1, w) end
  return string.rep(" ", w - len) .. str
end

local function padCenter(str, w)
  local len = unicode.len(str)
  if len >= w then return unicode.sub(str, 1, w) end
  local left = math.floor((w - len) / 2)
  return string.rep(" ", left) .. str .. string.rep(" ", w - len - left)
end

--------------------------------------------------------------------------------
-- [ГРАФИЧЕСКИЕ ПРИМИТИВЫ — БЕЗ МЕРЦАНИЯ]
--------------------------------------------------------------------------------
local function rect(x, y, w, h, col)
  if w <= 0 or h <= 0 then return end
  gpu.setBackground(col)
  gpu.fill(x, y, w, h, " ")
end

local function put(x, y, str, fg, bg)
  if bg then gpu.setBackground(bg) end
  if fg then gpu.setForeground(fg) end
  gpu.set(x, y, str)
end

local function drawBox(x, y, w, h, title, borderCol, fillCol, headerCol, titleCol)
  rect(x, y, w, h, fillCol)
  -- Верхняя полоса с заголовком
  rect(x, y, w, 1, headerCol)
  gpu.setBackground(headerCol)
  gpu.setForeground(borderCol)
  gpu.set(x, y, "┌" .. string.rep("─", w - 2) .. "┐")
  if title and title ~= "" then
    local t = " " .. title .. " "
    local tx = x + math.floor((w - unicode.len(t)) / 2)
    put(tx, y, t, titleCol or C.text, headerCol)
  end
  -- Боковые рамки
  gpu.setBackground(fillCol)
  gpu.setForeground(borderCol)
  if h > 2 then
    gpu.fill(x, y + 1, 1, h - 2, "│")
    gpu.fill(x + w - 1, y + 1, 1, h - 2, "│")
  end
  -- Нижняя рамка
  gpu.set(x, y + h - 1, "└" .. string.rep("─", w - 2) .. "┘")
end

local function drawBar(x, y, w, pct, fgCol, bgCol, markerPct)
  pct = clamp(pct, 0, 100)
  local filled = math.floor((w * pct / 100) + 0.5)
  gpu.setBackground(bgCol)
  if filled > 0 then
    gpu.setForeground(fgCol)
    gpu.set(x, y, string.rep("█", filled))
  end
  if w - filled > 0 then
    gpu.setForeground(C.border)
    gpu.set(x + filled, y, string.rep("░", w - filled))
  end
  -- Метка цели на прогресс-баре
  if markerPct then
    local mp = clamp(markerPct, 0, 100)
    local mx = x + math.floor((w - 1) * mp / 100 + 0.5)
    gpu.setBackground(mx < x + filled and fgCol or bgCol)
    gpu.setForeground(C.white)
    gpu.set(mx, y, "┃")
  end
end

local function btn(id, x, y, w, h, label, bg, fg, actionData)
  rect(x, y, w, h, bg)
  put(x, y + math.floor(h / 2), padCenter(label, w), fg or C.text, bg)
  buttons[id] = { x = x, y = y, w = w, h = h, bg = bg, fg = fg or C.text, label = label, data = actionData }
end

local function clearButtons()
  buttons = {}
end

local function flashButton(b)
  if not b then return end
  rect(b.x, b.y, b.w, b.h, C.accent)
  put(b.x, b.y + math.floor(b.h / 2), padCenter(b.label, b.w), C.black, C.accent)
  os.sleep(0.06)
  rect(b.x, b.y, b.w, b.h, b.bg)
  put(b.x, b.y + math.floor(b.h / 2), padCenter(b.label, b.w), b.fg, b.bg)
end

--------------------------------------------------------------------------------
-- [СТАБИЛИЗАТОР БЕЗ СКАЧКОВ И ОСЦИЛЛЯЦИИ]
--------------------------------------------------------------------------------
-- Работает в единицах RF/t с:
--  1. Фиксированным жёстким лимитом [minFlow, maxFlow] (по умолч. 0 .. 30M RF/t)
--  2. Ограничением скорости изменения гейта (maxRamp за 1 цикл)
--  3. Мёртвой зоной (deadband), чтобы не дёргать гейт вблизи цели
--  4. Целевой скоростью возврата desiredRate = -error / (settleTime * 20)
--  5. Отслеживанием собственного setFlow вместо шумного fluxGate.getFlow()
--  6. Аварийным отключением при просадке ниже safetyCutoffPct% от цели

local function computeStabilization(stored, dt)
  dt = clamp(dt, 0.1, 5.0)

  -- Аварийная защита ядра
  if CFG.safetyCutoffPct > 0 and CFG.targetEnergy > 0 then
    local safeFloor = CFG.targetEnergy * (CFG.safetyCutoffPct / 100)
    if stored < safeFloor then
      safetyTriggered = true
      setFlow = CFG.minFlow
      if math.abs(setFlow - lastSentFlow) > 0 then
        setGateFlow(setFlow)
        lastSentFlow = setFlow
      end
      statusText = "АВАРИЙНЫЙ СТОП (МАЛО ЗАРЯДА)"
      statusFg = C.white
      statusBg = C.bad
      return
    else
      safetyTriggered = false
    end
  else
    safetyTriggered = false
  end

  if paused then
    statusText = "ПАУЗА (ГЕЙТ УДЕРЖИВАЕТСЯ)"
    statusFg = C.black
    statusBg = C.warn
    return
  end

  local err = stored - CFG.targetEnergy
  local rate = emaDiff or 0
  local adj = 0

  if math.abs(err) <= CFG.deadband then
    -- Внутри мёртвой зоны: плавно гасим остаточный дрейф без рывков
    adj = rate * (CFG.response * 0.45)
    statusText = "СТАБИЛЬНО (В НОРМЕ)"
    statusFg = C.black
    statusBg = C.good
  else
    -- Целевая скорость изменения энергии ядра (RF/t)
    local desiredRate = -err / (math.max(10, CFG.settleTime) * 20)
    desiredRate = clamp(desiredRate, -CFG.maxFlow, CFG.maxFlow)

    -- Ошибка по скорости: сколько RF/t нужно добавить/убавить в гейт
    adj = (rate - desiredRate) * CFG.response

    if err < 0 then
      if rate > 0 then
        statusText = "ВОСПОЛНЕНИЕ К ЦЕЛИ"
        statusFg = C.black
        statusBg = C.accent
      else
        statusText = "РАЗРЯД! СНИЖЕНИЕ ГЕЙТА"
        statusFg = C.white
        statusBg = C.bad
      end
    else
      if rate < 0 then
        statusText = "ПЛАВНЫЙ СБРОС ИЗЛИШКОВ"
        statusFg = C.black
        statusBg = C.warn
      else
        statusText = "ПЕРЕПОЛНЕНИЕ! НАРАЩИВАНИЕ"
        statusFg = C.white
        statusBg = C.bad
      end
    end
  end

  -- Анти-скачок: ограничиваем максимальное изменение за один цикл
  adj = clamp(adj, -CFG.maxRamp, CFG.maxRamp)

  local candidate = clamp(setFlow + adj, CFG.minFlow, CFG.maxFlow)
  setFlow = candidate

  -- Отправляем команду только если разница существенная (анти-спам)
  if lastSentFlow < 0 or math.abs(setFlow - lastSentFlow) >= CFG.minDeltaSend then
    setGateFlow(setFlow)
    lastSentFlow = setFlow
  end
end

--------------------------------------------------------------------------------
-- [ВЕРХНЯЯ ШАПКА И ПОДВАЛ]
--------------------------------------------------------------------------------
local function drawTopBar()
  rect(1, 1, W, 1, C.header)
  put(2, 1, "◆ DRACONIC CORE STABILIZER " .. VERSION, C.accent, C.header)
  local rightInfo = string.format("ЛИМИТ: %sRF/t  │  ШАГ: %s  │  %s",
    fmt(CFG.maxFlow), fmt(CFG.maxRamp), paused and "PAUSED" or "ACTIVE")
  local rx = W - unicode.len(rightInfo) - 1
  if rx > 32 then
    put(rx, 1, rightInfo, paused and C.warn or C.good, C.header)
  end
end

local function drawFooter()
  rect(1, footerY, W, 2, C.bg)
  if viewMode == "main" then
    local bx = M
    btn("exit", bx, footerY, 9, 1, "ВЫХОД", C.badDim, C.bad); bx = bx + 11
    btn("pause", bx, footerY, 10, 1, paused and "СТАРТ" or "ПАУЗА", paused and C.goodDim or C.warnDim, paused and C.good or C.warn); bx = bx + 12
    btn("cut0", bx, footerY, 11, 1, "СТОП 0 RF", C.badDim, C.white); bx = bx + 13
    btn("sync", bx, footerY, 12, 1, "ЦЕЛЬ = ТЕК.", C.btn, C.accent); bx = bx + 14
    btn("settings", bx, footerY, 13, 1, "⚙ НАСТРОЙКИ", C.btnAccent, C.white); bx = bx + 15

    local credits = "DesOope • McSkill HitechClassic 1.7.10"
    local cx = W - unicode.len(credits) - M + 1
    if cx > bx + 2 then
      put(cx, footerY, credits, C.muted, C.bg)
    end
  else
    local bx = M
    btn("back", bx, footerY, 11, 1, "◀ НАЗАД", C.btn, C.text); bx = bx + 13
    btn("save", bx, footerY, 14, 1, "СОХРАНИТЬ", C.goodDim, C.good); bx = bx + 16
    btn("reset", bx, footerY, 16, 1, "СБРОС (30M)", C.warnDim, C.warn); bx = bx + 18

    if lastSavedMsg ~= "" and computer.uptime() < lastSavedUntil then
      put(bx, footerY, lastSavedMsg, C.good, C.bg)
    else
      put(bx, footerY, "Ctrl: ×10   Shift: ×100", C.muted, C.bg)
    end
  end
end

--------------------------------------------------------------------------------
-- [ОСНОВНОЙ ЭКРАН]
--------------------------------------------------------------------------------
local function drawMainStatic()
  clearButtons()
  rect(1, 1, W, H, C.bg)
  drawTopBar()

  -- Левая панель: Ядро
  drawBox(x1, panelY, panelW, panelH, "СОСТОЯНИЕ ЯДРА", C.border, C.panel, C.header, C.accent)
  put(x1 + 2, panelY + 2, "НАКОПЛЕНО:", C.muted, C.panel)
  put(x1 + 2, panelY + 4, "ЦЕЛЬ СТАБ.:", C.muted, C.panel)
  put(x1 + 2, panelY + 6, "ЕМКОСТЬ:", C.muted, C.panel)

  -- Кнопки +/- цели
  local btnX = x1 + panelW - 10
  btn("decTarget", btnX, panelY + 4, 3, 1, "-", C.btn, C.text)
  btn("incTarget", btnX + 4, panelY + 4, 3, 1, "+", C.btn, C.text)

  -- Правая панель: Энергия и Гейт
  drawBox(x2, panelY, panelW2, panelH, "ПОТОК И FLUX GATE", C.border, C.panel, C.header, C.accent)
  put(x2 + 2, panelY + 2, "БАЛАНС (dE/dt):", C.muted, C.panel)
  put(x2 + 2, panelY + 3, "ЗАДАНО ГЕЙТУ:", C.muted, C.panel)
  put(x2 + 2, panelY + 4, "ФАКТ. ПОТОК:", C.muted, C.panel)
  put(x2 + 2, panelY + 5, "ЛИМИТ ГЕЙТА:", C.muted, C.panel)

  -- График
  drawBox(graphX, graphY, graphW, graphH + 2, "ГРАФИК БАЛАНСА ПОТОКА (RF/t)", C.border, C.panel, C.header, C.muted)

  drawFooter()
end

local function drawGraph(delta)
  table.insert(energyHistory, delta)
  while #energyHistory > (graphW - 12) do table.remove(energyHistory, 1) end

  local gTopY = graphY + 1
  local gBottomY = graphY + graphH
  local innerH = gBottomY - gTopY + 1
  if innerH < 3 then return end

  local axisW = 10
  local plotX = graphX + axisW + 1
  local plotW = graphW - axisW - 2
  local midY = gTopY + math.floor(innerH / 2)
  local halfH = math.max(1, math.floor((innerH - 1) / 2))

  -- Авто-масштаб графика
  local maxVal = 1000
  for i = 1, #energyHistory do
    local av = math.abs(energyHistory[i] or 0)
    if av > maxVal then maxVal = av end
  end

  -- Подписи оси Y слева
  put(graphX + 1, gTopY, padLeft("+" .. fmt(maxVal), axisW - 1), C.good, C.panel)
  put(graphX + 1, midY, padLeft("0", axisW - 1), C.muted, C.panel)
  put(graphX + 1, gBottomY, padLeft("-" .. fmt(maxVal), axisW - 1), C.bad, C.panel)

  -- Разделительная линия оси
  gpu.setBackground(C.panel)
  gpu.setForeground(C.border)
  gpu.fill(graphX + axisW, gTopY, 1, innerH, "│")

  -- Столбцы графика (строго внутри gTopY..gBottomY)
  for i = 1, plotW do
    local x = plotX + i - 1
    local val = energyHistory[i] or 0
    local h = 0
    if math.abs(val) > 0 then
      h = math.ceil((math.abs(val) / maxVal) * halfH)
      if h > halfH then h = halfH end
    end

    -- Очищаем колонку
    gpu.setBackground(C.panel)
    gpu.fill(x, gTopY, 1, innerH, " ")

    -- Линия нуля
    gpu.setForeground(C.zeroLine)
    gpu.set(x, midY, "─")

    if val > 0 and h > 0 then
      local top = math.max(gTopY, midY - h)
      gpu.setBackground(C.panel)
      gpu.setForeground(C.good)
      gpu.fill(x, top, 1, midY - top, "█")
    elseif val < 0 and h > 0 then
      local bot = math.min(gBottomY, midY + h)
      gpu.setBackground(C.panel)
      gpu.setForeground(C.bad)
      gpu.fill(x, midY + 1, 1, bot - midY, "█")
    end
  end
end

local function updateMainLive(stored, delta, actualFlow)
  drawTopBar()

  -- Левая панель: числа
  local valW = 18
  local valX = x1 + panelW - valW - 2
  put(valX, panelY + 2, padRight(fmt(stored) .. " RF", valW), C.accent, C.panel)
  local targetValX = x1 + panelW - 12 - valW
  if targetValX < x1 + 14 then targetValX = x1 + 14 end
  put(targetValX, panelY + 4, padRight(fmt(CFG.targetEnergy) .. " RF", valW - 1), C.warn, C.panel)
  put(valX, panelY + 6, padRight(fmt(maxCoreCapacity) .. " RF", valW), C.muted, C.panel)

  -- Прогресс-бар ядра с отметкой цели
  local pct = maxCoreCapacity > 0 and (stored / maxCoreCapacity) * 100 or 0
  local targetPct = maxCoreCapacity > 0 and (CFG.targetEnergy / maxCoreCapacity) * 100 or 0
  local barX = x1 + 2
  local barW = panelW - 4
  put(barX, panelY + 7, padRight(string.format("Заряд: %.2f%%   Цель: %.2f%%", pct, targetPct), barW), C.text, C.panel)
  drawBar(barX, panelY + 8, barW, pct, C.accent, C.barBg, targetPct)

  -- Правая панель: поток и гейт
  local vX2 = x2 + panelW2 - valW - 2
  local dCol = delta > 0 and C.good or (delta < 0 and C.bad or C.muted)
  local dSign = delta > 0 and "+" or ""
  put(vX2, panelY + 2, padRight(dSign .. fmt(delta) .. " RF/t", valW), dCol, C.panel)
  put(vX2, panelY + 3, padRight(fmt(setFlow) .. " RF/t", valW), C.accent, C.panel)
  put(vX2, panelY + 4, padRight(fmt(actualFlow) .. " RF/t", valW), C.text, C.panel)

  local gatePct = CFG.maxFlow > 0 and (setFlow / CFG.maxFlow) * 100 or 0
  local gateCol = gatePct >= 95 and C.bad or (gatePct >= 75 and C.warn or C.good)
  put(vX2, panelY + 5, padRight(fmt(CFG.maxFlow) .. " RF/t", valW), C.warn, C.panel)

  local barX2 = x2 + 2
  local barW2 = panelW2 - 4
  drawBar(barX2, panelY + 6, barW2, gatePct, gateCol, C.barBg)

  -- Баннер статуса
  rect(x2 + 2, panelY + 7, barW2, 2, statusBg)
  put(x2 + 2, panelY + 7, padCenter(statusText, barW2), statusFg, statusBg)
  local errStr = string.format("Отклонение: %s%s RF", (stored - CFG.targetEnergy) > 0 and "+" or "", fmt(stored - CFG.targetEnergy))
  put(x2 + 2, panelY + 8, padCenter(errStr, barW2), statusFg, statusBg)

  drawGraph(delta)
end

--------------------------------------------------------------------------------
-- [ЭКРАН НАСТРОЕК]
--------------------------------------------------------------------------------
local SETTINGS_ITEMS = {
  { key = "maxFlow",         label = "Макс. выход гейта (RF/t)",  step = 1*10^6,  ctrl = 5*10^6,   shift = 10*10^6,  min = 0,       max = 2*10^9,  kind = "rf" },
  { key = "minFlow",         label = "Мин. выход гейта (RF/t)",   step = 1*10^6,  ctrl = 5*10^6,   shift = 10*10^6,  min = 0,       max = 2*10^9,  kind = "rf" },
  { key = "maxRamp",         label = "Макс. шаг/цикл (анти-рывок)", step = 100*10^3, ctrl = 500*10^3, shift = 2*10^6, min = 10*10^3, max = 500*10^6, kind = "rf" },
  { key = "settleTime",      label = "Время возврата к цели (с)", step = 10,      ctrl = 30,       shift = 60,       min = 10,      max = 3600,    kind = "sec" },
  { key = "response",        label = "Коэф. реакции (демпфиров.)", step = 0.05,    ctrl = 0.10,     shift = 0.20,     min = 0.05,    max = 0.90,    kind = "f2" },
  { key = "deadband",        label = "Мёртвая зона цели (RF)",    step = 100*10^6, ctrl = 500*10^6, shift = 1*10^9,  min = 0,       max = 100*10^9, kind = "rf" },
  { key = "emaAlpha",        label = "Сглаживание потока (EMA)",  step = 0.05,    ctrl = 0.10,     shift = 0.20,     min = 0.05,    max = 0.80,    kind = "f2" },
  { key = "interval",        label = "Интервал цикла (сек)",      step = 0.5,     ctrl = 1.0,      shift = 2.0,      min = 0.5,     max = 5.0,     kind = "f1" },
  { key = "safetyCutoffPct", label = "Авар. стоп (< % от цели)",  step = 1.0,     ctrl = 5.0,      shift = 10.0,     min = 0.0,     max = 50.0,    kind = "pct" },
}

local function fmtSetting(val, kind)
  if kind == "rf" then return fmt(val) .. " RF"
  elseif kind == "sec" then return string.format("%d сек", math.floor(val))
  elseif kind == "pct" then return val <= 0 and "ВЫКЛ" or string.format("%.0f%%", val)
  elseif kind == "f2" then return string.format("%.2f", val)
  elseif kind == "f1" then return string.format("%.1f сек", val)
  else return tostring(val) end
end

local function drawSettingsScreen()
  clearButtons()
  rect(1, 1, W, H, C.bg)
  drawTopBar()

  local boxW = W - (M * 2)
  local boxH = H - 5
  drawBox(M, 3, boxW, boxH, "⚙ НАСТРОЙКИ СТАБИЛИЗАЦИИ И ЛИМИТОВ", C.border, C.panel, C.header, C.accent)

  local rowY = 5
  local rowStep = 2
  local labelX = M + 3
  local valX = M + boxW - 30
  local btnMinusX = valX - 10
  local btnPlusX = valX + 18

  for idx, item in ipairs(SETTINGS_ITEMS) do
    local y = rowY + (idx - 1) * rowStep
    if y < 3 + boxH - 2 then
      if idx % 2 == 0 then
        rect(M + 2, y, boxW - 4, 1, C.panelAlt)
      end
      local bg = (idx % 2 == 0) and C.panelAlt or C.panel
      put(labelX, y, item.label, C.text, bg)
      put(valX, y, padCenter(fmtSetting(CFG[item.key], item.kind), 16), C.accent, bg)
      btn("s_dec_" .. idx, btnMinusX, y, 5, 1, " - ", C.btn, C.text, { idx = idx, dir = -1 })
      btn("s_inc_" .. idx, btnPlusX, y, 5, 1, " + ", C.btn, C.text, { idx = idx, dir = 1 })
    end
  end

  local hintY = math.min(rowY + #SETTINGS_ITEMS * rowStep + 1, 3 + boxH - 2)
  put(labelX, hintY, "Совет: для идеальной плавности держите Время возврата 90–180с, а Макс. шаг ≤ 5% от лимита гейта.", C.muted, C.panel)

  drawFooter()
end

--------------------------------------------------------------------------------
-- [ОБРАБОТКА НАЖАТИЙ]
--------------------------------------------------------------------------------
local function handleTouch(x, y)
  for id, b in pairs(buttons) do
    if x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h then
      if id == "exit" then
        running = false
      elseif id == "pause" then
        paused = not paused
        computer.beep(paused and 600 or 900, 0.05)
        drawFooter()
      elseif id == "cut0" then
        setFlow = 0
        lastSentFlow = 0
        setGateFlow(0)
        paused = true
        computer.beep(400, 0.12)
        drawFooter()
      elseif id == "sync" then
        CFG.targetEnergy = rfStorage.getEnergyStored()
        saveConfig()
        computer.beep(1000, 0.05)
        flashButton(b)
      elseif id == "settings" then
        viewMode = "settings"
        drawSettingsScreen()
      elseif id == "back" then
        viewMode = "main"
        drawMainStatic()
      elseif id == "save" then
        local ok = saveConfig()
        lastSavedMsg = ok and "✓ СОХРАНЕНО" or "✗ ОШИБКА ЗАПИСИ"
        lastSavedUntil = computer.uptime() + 2.5
        computer.beep(1100, 0.05)
        drawFooter()
      elseif id == "reset" then
        CFG = copyTable(DEFAULT_CFG)
        if CFG.targetEnergy > maxCoreCapacity then
          CFG.targetEnergy = math.floor(maxCoreCapacity * 0.5)
        end
        setFlow = clamp(setFlow, CFG.minFlow, CFG.maxFlow)
        lastSavedMsg = "↺ СБРОШЕНО"
        lastSavedUntil = computer.uptime() + 2.5
        computer.beep(700, 0.07)
        drawSettingsScreen()
      elseif id == "incTarget" or id == "decTarget" then
        local step = CFG.btnStep
        if keyboard.isShiftDown() then step = CFG.btnStepShift
        elseif keyboard.isControlDown() then step = CFG.btnStepCtrl end
        if id == "decTarget" then CFG.targetEnergy = CFG.targetEnergy - step
        else CFG.targetEnergy = CFG.targetEnergy + step end
        CFG.targetEnergy = clamp(CFG.targetEnergy, 0, maxCoreCapacity)
        computer.beep(1000, 0.03)
        flashButton(b)
      elseif b.data and b.data.idx then
        local item = SETTINGS_ITEMS[b.data.idx]
        local step = item.step
        if keyboard.isShiftDown() then step = item.shift
        elseif keyboard.isControlDown() then step = item.ctrl end
        CFG[item.key] = clamp(CFG[item.key] + (step * b.data.dir), item.min, item.max)
        if CFG.minFlow > CFG.maxFlow then
          if item.key == "minFlow" then CFG.maxFlow = CFG.minFlow
          else CFG.minFlow = CFG.maxFlow end
        end
        setFlow = clamp(setFlow, CFG.minFlow, CFG.maxFlow)
        computer.beep(950, 0.03)
        drawSettingsScreen()
      end
      break
    end
  end
end

--------------------------------------------------------------------------------
-- [ГЛАВНЫЙ ЦИКЛ]
--------------------------------------------------------------------------------
drawMainStatic()

local prevTime = computer.uptime()
local prevEnergy = rfStorage.getEnergyStored()
local lastUpdate = prevTime - CFG.interval

-- При первом запуске синхронизируем гейт в безопасный диапазон
setFlow = clamp(setFlow, CFG.minFlow, CFG.maxFlow)
setGateFlow(setFlow)
lastSentFlow = setFlow

while running do
  local ev = { event.pull(0.1) }
  if ev[1] == "touch" then
    handleTouch(ev[3], ev[4])
  elseif ev[1] == "interrupted" then
    running = false
  end

  local nowTime = computer.uptime()
  local dt = nowTime - lastUpdate

  if dt >= CFG.interval then
    local nowEnergy = rfStorage.getEnergyStored()
    local elapsed = nowTime - prevTime
    if elapsed < 0.1 then elapsed = 0.1 end

    local rawDiff = (nowEnergy - prevEnergy) / (elapsed * 20)
    if emaDiff == nil then
      emaDiff = rawDiff
    else
      emaDiff = emaDiff + (rawDiff - emaDiff) * CFG.emaAlpha
    end

    computeStabilization(nowEnergy, elapsed)

    if viewMode == "main" then
      updateMainLive(nowEnergy, emaDiff, getGateActualFlow())
    elseif lastSavedMsg ~= "" and nowTime >= lastSavedUntil then
      lastSavedMsg = ""
      drawFooter()
    end

    prevTime = nowTime
    prevEnergy = nowEnergy
    lastUpdate = nowTime
  end
end

gpu.setBackground(0x000000)
gpu.setForeground(0xFFFFFF)
term.clear()
print("Draconic Core Stabilizer " .. VERSION .. " остановлен.")
