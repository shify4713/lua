-- /home/obmen/installer.lua wget -f "https://raw.githubusercontent.com/shify4713/lua/refs/heads/main/TradeOre/installer.lua?t=1" /home/installer.lua

local fs = require("filesystem")
local internet = require("internet")
local shell = require("shell")

local BASE_URL = "https://raw.githubusercontent.com/shify4713/lua/refs/heads/main/TradeOre/"
local INSTALL_DIR = "/home/obmen"

local FILES = {
  "config.lua",
  "me_logic.lua",
  "gui.lua",
  "main.lua",
}

local function download(url)
  local ok, req = pcall(internet.request, url)
  if not ok or not req then
    return nil, "не удалось открыть запрос"
  end

  local chunks = {}
  local read_ok, read_err = pcall(function()
    for chunk in req do
      if chunk then
        chunks[#chunks + 1] = chunk
      end
    end
  end)

  if not read_ok then
    return nil, tostring(read_err)
  end

  local data = table.concat(chunks)
  if #data == 0 then
    return nil, "пустой ответ"
  end

  -- Быстрая защита от HTML 404/страниц ошибок GitHub
  if data:match("^%s*<!DOCTYPE") or data:match("^%s*<html") then
    return nil, "получен HTML вместо Lua (проверь путь/ветку)"
  end

  return data
end

local function install()
  print("=== УСТАНОВКА АВТО-ОБМЕННИКА ===")
  fs.makeDirectory(INSTALL_DIR)

  for _, file in ipairs(FILES) do
    io.write(string.format("Скачивание %-14s ", file))
    local url = BASE_URL .. file
    local content, err = download(url)

    if not content then
      print("[ОШИБКА: " .. err .. "]")
      return false
    end

    local path = fs.concat(INSTALL_DIR, file)
    local f, open_err = io.open(path, "w")
    if not f then
      print("[ОШИБКА ЗАПИСИ: " .. tostring(open_err) .. "]")
      return false
    end

    f:write(content)
    f:close()
    print("[OK]")
  end

  -- Удобный лаунчер в /home/obmen.lua (чтобы запускать из любого места)
  local launcher = io.open("/home/obmen.lua", "w")
  if launcher then
    launcher:write([[
package.path = "/home/obmen/?.lua;" .. package.path
dofile("/home/obmen/main.lua")
]])
    launcher:close()
  end

  print("Готово! Папка: " .. INSTALL_DIR)
  print("Запуск: obmen  (или cd /home/obmen && main)")
  return true
end

install()
