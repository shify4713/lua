-- /obmen/gui.lua
local component = require("component")
local term = require("term")
local unicode = require("unicode")
local gpu = component.gpu

local maxW, maxH = gpu.maxResolution()
local optW = math.min(maxW, maxH * 2.2)
gpu.setResolution(optW, maxH)

local gui = {}
gui.buttons = {}

gui.COLORS = {
    bg          = 0x0d0d12,
    panel       = 0x15151c,
    tile        = 0x1c1c26,
    tileAlt     = 0x22222e,
    header      = 0x1a1a28,
    accent      = 0x00b4d8,
    accentDark  = 0x0077b6,
    text        = 0xe8e8e8,
    dim         = 0x8a8a9a,
    good        = 0x2dd4a8,
    warn        = 0xf0a500,
    bad         = 0xf04343,
    btn         = 0x2a2a38,
    btnHover    = 0x3a3a4c,
    inputBg     = 0x0a0a10,
    inputFocus  = 0x1e1e2a,
    modalBg     = 0x12121a,
}

local W, H = gpu.getResolution()

local function rect(x, y, w, h, col)
    gpu.setBackground(col)
    gpu.fill(x, y, w, h, " ")
end

local function text(x, y, str, fg, bg)
    if bg then gpu.setBackground(bg) end
    gpu.setForeground(fg or gui.COLORS.text)
    gpu.set(x, y, str)
end

local function center(x, y, w, str, fg, bg)
    if bg then gpu.setBackground(bg) end
    gpu.fill(x, y, w, 1, " ")
    local px = x + math.floor((w - unicode.len(str)) / 2)
    if fg then gpu.setForeground(fg) end
    gpu.set(px, y, str)
end

function gui.btn(id, x, y, w, h, str, bg, fg)
    rect(x, y, w, h, bg)
    center(x, y + math.floor(h / 2), w, str, fg or gui.COLORS.text, bg)
    gui.buttons[id] = {x = x, y = y, w = w, h = h}
end

function gui.drawMain(trades, isChestFull)
    gpu.setBackground(gui.COLORS.bg)
    term.clear()
    gui.buttons = {}

    -- Шапка
    rect(1, 1, W, 3, gui.COLORS.header)
    center(1, 2, W, "◈  АВТОМАТИЧЕСКИЙ ОБМЕННИК РУД  ◈", gui.COLORS.accent, gui.COLORS.header)
    gui.btn("admin_login", W - 13, 2, 11, 1, "АДМИН", gui.COLORS.btn, gui.COLORS.dim)

    if isChestFull then
        rect(3, 5, W - 6, 1, gui.COLORS.bad)
        center(3, 5, W - 6, "⚠  СУНДУК ВЫДАЧИ ПЕРЕПОЛНЕН — ОСВОБОДИТЕ МЕСТО  ⚠", gui.COLORS.text, gui.COLORS.bad)
    else
        text(4, 5, "Положи руду в левый сундук — получишь слитки в правый", gui.COLORS.dim, gui.COLORS.bg)
    end

    if #trades == 0 then
        text(4, 8, "Обменов пока нет. Зайди в админку и добавь.", gui.COLORS.dim, gui.COLORS.bg)
    else
        local y = 7
        for i, t in ipairs(trades) do
            if y > H - 2 then break end

            local bg = (i % 2 == 0) and gui.COLORS.tile or gui.COLORS.tileAlt
            rect(3, y, W - 6, 1, bg)

            local left = t.in_label .. "  ×1"
            local mid  = "→"
            local right = t.out_label .. "  ×" .. t.ratio
            local stock = "склад: " .. tostring(t.stock or 0)

            text(5, y, left, gui.COLORS.warn, bg)
            text(5 + unicode.len(left) + 2, y, mid, gui.COLORS.dim, bg)
            text(5 + unicode.len(left) + 5, y, right, gui.COLORS.good, bg)
            text(W - 4 - unicode.len(stock), y, stock, gui.COLORS.dim, bg)

            y = y + 2
        end
    end
end

function gui.drawAdmin(substate, items, page, maxPage)
    gpu.setBackground(gui.COLORS.bg)
    term.clear()
    gui.buttons = {}

    rect(1, 1, W, 3, gui.COLORS.header)
    center(1, 2, W, "ПАНЕЛЬ АДМИНИСТРАТОРА", gui.COLORS.accent, gui.COLORS.header)

    gui.btn("adm_trades", 4, 5, 14, 2, "ОБМЕНЫ", substate == "trades" and gui.COLORS.accentDark or gui.COLORS.btn)
    gui.btn("adm_logs", 20, 5, 14, 2, "ЛОГИ", substate == "logs" and gui.COLORS.accentDark or gui.COLORS.btn)
    gui.btn("close_admin", W - 16, 5, 14, 2, "ВЫХОД", gui.COLORS.bad)

    rect(3, 8, W - 6, H - 13, gui.COLORS.panel)

    if items then
        if substate == "logs" then
            local y = 9
            for _, el in ipairs(items) do
                if y >= H - 5 then break end
                local str = tostring(type(el) == "table" and el.item or el)
                local col = str:match("ОБМЕН") and gui.COLORS.good or gui.COLORS.bad
                text(5, y, unicode.sub(str, 1, W - 12), col, gui.COLORS.panel)
                y = y + 1
            end
        else
            local y = 9
            for i, el in ipairs(items) do
                if y > H - 6 then break end
                local bg = (i % 2 == 0) and gui.COLORS.tile or gui.COLORS.tileAlt
                rect(5, y, W - 10, 1, bg)

                local line = el.item.in_label .. "  →  " .. el.item.out_label .. " ×" .. el.item.ratio
                text(7, y, line, gui.COLORS.text, bg)
                gui.btn("adm_del_" .. el.origIdx, W - 17, y, 10, 1, "УДАЛИТЬ", gui.COLORS.bad)

                y = y + 2
            end
        end
    end

    local py = H - 4
    if substate == "trades" then
        gui.btn("adm_add", 4, py, 22, 2, "+ ДОБАВИТЬ ОБМЕН", gui.COLORS.good)
    end

    if maxPage > 1 then
        local cx = math.floor(W / 2)
        if page > 1 then gui.btn("adm_prev", cx - 16, py, 12, 2, "← НАЗАД", gui.COLORS.btn) end
        center(cx - 3, py + 1, 8, page .. " / " .. maxPage, gui.COLORS.dim, gui.COLORS.bg)
        if page < maxPage then gui.btn("adm_next", cx + 6, py, 12, 2, "ВПЕРЁД →", gui.COLORS.btn) end
    end
end

function gui.drawEditorModal(data)
    gui.buttons = {}
    local w, h = 68, 15
    local x = math.floor((W - w) / 2)
    local y = math.floor((H - h) / 2)

    rect(x - 1, y - 1, w + 2, h + 2, gui.COLORS.accentDark)
    rect(x, y, w, h, gui.COLORS.modalBg)
    rect(x, y, w, 2, gui.COLORS.accent)
    center(x, y, w, "НАСТРОЙКА ОБМЕНА", gui.COLORS.text, gui.COLORS.accent)

    text(x + 4, y + 3, "Вход (руда):", gui.COLORS.dim, gui.COLORS.modalBg)
    local bgIn = data.focus == "in_label" and gui.COLORS.inputFocus or gui.COLORS.inputBg
    gui.btn("focus_in", x + 4, y + 4, w - 8, 1, data.in_label .. (data.focus == "in_label" and " ▌" or ""), bgIn)

    text(x + 4, y + 6, "Выход (слиток):", gui.COLORS.dim, gui.COLORS.modalBg)
    local bgOut = data.focus == "out_label" and gui.COLORS.inputFocus or gui.COLORS.inputBg
    gui.btn("focus_out", x + 4, y + 7, w - 8, 1, data.out_label .. (data.focus == "out_label" and " ▌" or ""), bgOut)

    text(x + 4, y + 9, "Сколько слитков за 1 руду:", gui.COLORS.dim, gui.COLORS.modalBg)
    local bgR = data.focus == "ratio" and gui.COLORS.inputFocus or gui.COLORS.inputBg
    gui.btn("focus_ratio", x + 4, y + 10, w - 8, 1, data.ratio .. (data.focus == "ratio" and " ▌" or ""), bgR, gui.COLORS.warn)

    gui.btn("ed_save", x + 4, y + h - 3, 28, 2, "СОХРАНИТЬ", gui.COLORS.good)
    gui.btn("ed_cancel", x + 36, y + h - 3, 28, 2, "ОТМЕНА", gui.COLORS.bad)
end

function gui.drawNotification(title, message, isError)
    gui.buttons = {}
    local w, h = 56, 9
    local x = math.floor((W - w) / 2)
    local y = math.floor((H - h) / 2)
    local titleCol = isError and gui.COLORS.bad or gui.COLORS.good

    rect(x, y, w, h, gui.COLORS.modalBg)
    rect(x, y, w, 2, titleCol)
    center(x, y, w, title, gui.COLORS.text, titleCol)
    center(x, y + 4, w, message, gui.COLORS.text, gui.COLORS.modalBg)
    gui.btn("close_modal", x + 18, y + h - 3, 20, 1, "ОК", gui.COLORS.btn)
end

function gui.checkClick(x, y)
    for id, b in pairs(gui.buttons) do
        if x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h then
            return id
        end
    end
    return nil
end

return gui