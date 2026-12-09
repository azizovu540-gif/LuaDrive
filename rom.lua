-- rom.lua: загрузка ROM (.bin/.md/.gen и интерливнутый .smd) и разбор заголовка
local ffi = require("ffi")

local rom = {}

local function trim(s)
  s = s:gsub("[%z\r\n\t ]+$", "")
  s = s:gsub("^[ ]+", "")
  return s
end

local function pow2ceil(n)
  local p = 0x10000
  while p < n do p = p * 2 end
  return p
end

-- data: Lua-строка с содержимым файла.
-- Возвращает: buf (uint8_t[alloc]), size, alloc, info   |   nil, ошибка
function rom.load(data)
  local len = #data
  if len < 0x200 then return nil, "file is too small to be a Mega Drive ROM" end

  local is_smd = (len % 16384 == 512) and data:byte(9) == 0xAA and data:byte(10) == 0xBB
  local size, alloc, buf

  if is_smd then
    -- SMD: 512 байт заголовка, затем блоки по 16 КБ:
    -- первые 8 КБ блока = нечётные байты, вторые 8 КБ = чётные байты.
    size  = len - 512
    alloc = pow2ceil(size)
    buf   = ffi.new("uint8_t[?]", alloc)
    ffi.fill(buf, alloc, 0xFF)
    local src = ffi.cast("const uint8_t*", data)
    for b = 0, size / 16384 - 1 do
      local sb, db = 512 + b * 16384, b * 16384
      for i = 0, 8191 do
        buf[db + i * 2 + 1] = src[sb + i]
        buf[db + i * 2]     = src[sb + 8192 + i]
      end
    end
  else
    size  = len
    alloc = pow2ceil(size)
    buf   = ffi.new("uint8_t[?]", alloc)
    ffi.fill(buf, alloc, 0xFF)
    ffi.copy(buf, data, size)
  end

  local function str(off, n) return trim(ffi.string(buf + off, n)) end
  local function be32(off)
    return ((buf[off] * 256 + buf[off + 1]) * 256 + buf[off + 2]) * 256 + buf[off + 3]
  end

  local info = {
    size      = size,
    alloc     = alloc,
    smd       = is_smd,
    console   = str(0x100, 16),
    copyright = str(0x110, 16),
    domestic  = str(0x120, 48),
    overseas  = str(0x150, 48),
    serial    = str(0x180, 14),
    checksum  = buf[0x18E] * 256 + buf[0x18F],
    devices   = str(0x190, 16),
    rom_start = be32(0x1A0),
    rom_end   = be32(0x1A4),
    ram_start = be32(0x1A8),
    ram_end   = be32(0x1AC),
    region    = str(0x1F0, 16),
  }
  info.valid = info.console:sub(1, 4) == "SEGA"
  info.title = (info.overseas ~= "" and info.overseas) or info.domestic or "?"

  -- Регион: старый формат (буквы J/U/E) или новый (hex-маска: 1=J, 4=U, 8=E)
  local hasJ, hasU, hasE = false, false, false
  local reg = info.region
  if reg:match("^[0-9A-Fa-f]$") then
    local m = tonumber(reg, 16)
    hasJ = (m % 2) == 1
    hasU = (math.floor(m / 4) % 2) == 1
    hasE = (math.floor(m / 8) % 2) == 1
  else
    hasJ = reg:find("J") ~= nil
    hasU = reg:find("U") ~= nil
    hasE = reg:find("E") ~= nil
  end
  if not (hasJ or hasU or hasE) then hasU = true end
  -- Предпочитаем NTSC (U, затем J); PAL только если игра только для Европы
  info.pal      = hasE and not (hasU or hasJ)
  info.overseas_flag = (hasU or hasE) and 1 or 0     -- бит 7 регистра версии

  -- SRAM из заголовка: "RA" 0xF8/0xE8 ... start/end
  if buf[0x1B0] == 0x52 and buf[0x1B1] == 0x41 then
    local s, e = be32(0x1B4), be32(0x1B8)
    if s >= 0x200000 and e >= s and e < 0x400000 and (e - s) < 0x100000 then
      local mode
      if s % 2 == 1 then mode = 1                 -- только нечётные адреса
      elseif buf[0x1B2] == 0xE8 then mode = 0     -- 16 бит (оба байта)
      else mode = 2 end                           -- только чётные адреса
      info.sram = { start = s, stop = e, mode = mode }
    end
  end

  return buf, size, alloc, info
end

return rom
