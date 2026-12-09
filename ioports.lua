-- ioports.lua: порты ввода-вывода 0xA10000-0xA1001F (геймпады 3/6 кнопок, версия)
-- Файл назван не io.lua, потому что require("io") вернул бы стандартную библиотеку Lua.
local ffi = require("ffi")
local bit = require("bit")
local band, bor, bnot, rshift = bit.band, bit.bor, bit.bnot, bit.rshift

local pads = {}

-- Маски кнопок (active-high во внутреннем состоянии)
pads.UP, pads.DOWN, pads.LEFT, pads.RIGHT = 0x001, 0x002, 0x004, 0x008
pads.B, pads.C, pads.A, pads.START        = 0x010, 0x020, 0x040, 0x080
pads.Z, pads.Y, pads.X, pads.MODE         = 0x100, 0x200, 0x400, 0x800

-- Регистр версии (0xA10001): bit7 = overseas(1)/Japan(0), bit6 = PAL, bit5 = нет Mega-CD, bits0-3 = версия (0 → TMSS не нужен)
pads.version = 0xA0

local state  = ffi.new("uint16_t[2]")     -- нажатые кнопки порта 1/2
local data   = ffi.new("uint8_t[3]")      -- защёлки данных (порт 1, 2, EXT)
local ctrl   = ffi.new("uint8_t[3]")      -- регистры направления
local count  = ffi.new("uint8_t[3]")      -- счётчик циклов TH для 6-кнопочного
local serial = ffi.new("uint8_t[16]")     -- регистры 7..F (serial) — просто хранилище
pads.pad_type = ffi.new("uint8_t[2]", { 3, 3 })   -- 3 или 6 кнопок

function pads.reset()
  ffi.fill(data, 3, 0); ffi.fill(ctrl, 3, 0); ffi.fill(count, 3, 0); ffi.fill(serial, 16, 0)
end

function pads.set(port, mask)     state[port] = band(mask, 0xFFF) end
function pads.press(port, mask)   state[port] = bor(state[port], mask) end
function pads.release(port, mask) state[port] = band(state[port], bnot(mask)) end

-- Таймаут 6-кнопочного геймпада (~1.5 мс простоя TH) приближаем сбросом раз в кадр
function pads.new_frame() count[0] = 0; count[1] = 0 end

-- Текущий уровень линии TH (бит 6): вход подтянут к 1
local function th_of(n)
  if band(ctrl[n], 0x40) ~= 0 then return band(data[n], 0x40) end
  return 0x40
end

-- Входные биты 0..5 (active-low) в зависимости от TH
local function pad_input(n)
  local ns = bnot(state[n])
  local th = th_of(n)
  local six = pads.pad_type[n] == 6
  local c = count[n]
  if th ~= 0 then
    if six and c == 3 then
      -- C B Mode X Y Z
      return bor(band(ns, 0x30), band(rshift(ns, 8), 0x0F))
    end
    return band(ns, 0x3F)                                  -- C B R L D U
  else
    if six and c == 2 then
      return band(rshift(ns, 2), 0x30)                     -- Start A 0 0 0 0 (ID 6-кн.)
    elseif six and c == 3 then
      return bor(band(rshift(ns, 2), 0x30), 0x0F)          -- Start A 1 1 1 1
    end
    return bor(band(ns, 0x03), band(rshift(ns, 2), 0x30))  -- Start A 0 0 D U
  end
end

-- r = (addr >> 1) & 0xF (регистры лежат по нечётным адресам)
function pads.read(r)
  if r == 0 then
    return pads.version
  elseif r == 1 or r == 2 then
    local n, c = r - 1, ctrl[r - 1]
    local inp = bor(pad_input(n), th_of(n))
    return band(bor(band(data[n], c), band(inp, bnot(c))), 0x7F)
  elseif r == 3 then
    return band(bor(band(data[2], ctrl[2]), band(0x7F, bnot(ctrl[2]))), 0x7F)
  elseif r <= 6 then
    return ctrl[r - 4]
  end
  return serial[r]
end

function pads.write(r, v)
  v = band(v, 0xFF)
  if r >= 1 and r <= 3 then
    local n = r - 1
    local old = th_of(n)
    data[n] = v
    if old == 0 and th_of(n) ~= 0 then count[n] = band(count[n] + 1, 3) end
  elseif r >= 4 and r <= 6 then
    local n = r - 4
    local old = th_of(n)
    ctrl[n] = v
    if old == 0 and th_of(n) ~= 0 then count[n] = band(count[n] + 1, 3) end
  elseif r >= 7 then
    serial[r] = v
  end
end

return pads
