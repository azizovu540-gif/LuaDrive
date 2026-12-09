-- bus.lua: шина памяти M68K (24-битная адресация, Big-Endian поверх Little-Endian FFI)
--
-- Карта памяти:
--   000000-3FFFFF  ROM картриджа (+ маппер Sega для ROM > 4 МБ, SRAM по заголовку)
--   A00000-A0FFFF  адресное пространство Z80 (RAM 8 КБ, YM2612, банк-регистр, PSG)
--   A10000-A1001F  порты ввода-вывода (версия, геймпады)
--   A11100         Z80 BUSREQ        A11200  Z80 RESET
--   A130F1-A130FF  SRAM-контроль и банки маппера Sega (SSF2)
--   C00000-C0001F  порты VDP (Data, Control, HV, PSG)
--   E00000-FFFFFF  Work RAM 64 КБ (зеркалится)
--
-- Правила производительности: ни одной аллокации в read*/write*; вся память — ffi-массивы.
-- Значения 32 бит возвращаются как беззнаковые Lua-числа (0..4294967295).
-- Невыровненный 16/32-битный доступ маскируется (чётность адреса); address error — задача CPU-ядра.
local ffi = require("ffi")
local bit = require("bit")

local band, bor, lshift, rshift, bswap = bit.band, bit.bor, bit.lshift, bit.rshift, bit.bswap

local bus = {}

-- внешние устройства (bus.init)
local vdp, z80, pads, audio

-- ===================== память =====================
local ram    = ffi.new("uint8_t[0x10000]")        -- M68K Work RAM, хранится в Big-Endian порядке байт
local ram16  = ffi.cast("uint16_t*", ram)
local z80ram = ffi.new("uint8_t[0x2000]")
bus.ram, bus.z80ram = ram, z80ram

-- ===================== Endianness =====================
-- 68000 — Big-Endian, LuaJIT/x86/ARM — Little-Endian. Байтовые массивы хранят данные в порядке 68000,
-- а 16-битное слово читается через uint16_t* и разворачивается bswap'ом.
-- bswap16: lshift(x,16) кладёт слово в старшую половину (лишние биты отбрасываются), bswap возвращает его развёрнутым.
local function bswap16(x) return bswap(lshift(x, 16)) end
local function bswap32(x)
  local r = bswap(x)
  if r < 0 then r = r + 4294967296 end
  return r
end
bus.bswap16, bus.bswap32 = bswap16, bswap32

-- ===================== ROM / маппер =====================
local rom      = ffi.new("uint8_t[2]")
local rom16    = ffi.cast("uint16_t*", rom)
local rom_mask, rom_size = 0, 0
local bank_base = ffi.new("uint32_t[8]")          -- 8 окон по 512 КБ в 0x000000-0x3FFFFF
local mapper_enabled = false                       -- ROM > 4 МБ → SSF2-маппер
bus.rom_info = nil

-- ===================== SRAM =====================
local sram, sram_size = nil, 0
local sram_present, sram_start, sram_end, sram_mode = false, 0, 0, 0
local sram_ctrl = 0                                -- A130F1: bit0 = SRAM вместо ROM, bit1 = защита записи
local sram_lo, sram_hi = 0x7FFFFFFF, 0             -- активное окно (lo > hi → выключено)
bus.sram_dirty = false

local function sram_update()
  if sram_present and (rom_size <= 0x200000 or band(sram_ctrl, 1) ~= 0) then
    sram_lo, sram_hi = sram_start, sram_end
  else
    sram_lo, sram_hi = 0x7FFFFFFF, 0
  end
end

local function sram_rd8(a)
  local o = a - sram_start
  if sram_mode == 0 then return sram[o]
  elseif sram_mode == 1 then
    if band(a, 1) == 1 then return sram[rshift(o, 1)] end
    return 0xFF
  else
    if band(a, 1) == 0 then return sram[rshift(o, 1)] end
    return 0xFF
  end
end

local function sram_wr8(a, v)
  if band(sram_ctrl, 2) ~= 0 then return end       -- защита записи
  local o = a - sram_start
  if sram_mode == 0 then sram[o] = band(v, 0xFF)
  elseif sram_mode == 1 then
    if band(a, 1) == 1 then sram[rshift(o, 1)] = band(v, 0xFF) end
  else
    if band(a, 1) == 0 then sram[rshift(o, 1)] = band(v, 0xFF) end
  end
  bus.sram_dirty = true
end

function bus.get_sram() return sram, sram_size end

function bus.load_sram(str)
  if sram and str and #str > 0 then
    ffi.copy(sram, str, math.min(#str, sram_size))
  end
end

-- ===================== Z80-пространство =====================
-- Общий декодер адресов 0000-7FFF Z80 (окно 8000-FFFF — банк на шину 68000, только со стороны Z80)
local function zspace_read(a)
  if a < 0x4000 then return z80ram[band(a, 0x1FFF)]         -- 8 КБ RAM, зеркало
  elseif a < 0x6000 then return audio.ym_read(band(a, 3)) end
  return 0xFF
end

local function zspace_write(a, v)
  if a < 0x4000 then z80ram[band(a, 0x1FFF)] = band(v, 0xFF)
  elseif a < 0x6000 then audio.ym_write(band(a, 3), band(v, 0xFF))
  elseif a < 0x6100 then z80.write_bank(v)                  -- 6000: банк-регистр
  elseif a >= 0x7F11 and a <= 0x7F17 and band(a, 1) == 1 then
    audio.psg_write(band(v, 0xFF))                          -- 7F11/13/15/17: SN76489
  end
end

-- Доступ 68000 к пространству Z80 разрешён только при захваченной шине (BUSREQ)
local function z80area_read8(a)
  if not z80.busreq then return 0xFF end
  a = band(a, 0xFFFF)
  if a >= 0x8000 then return 0xFF end
  return zspace_read(a)
end

local function z80area_write8(a, v)
  if not z80.busreq then return end
  a = band(a, 0xFFFF)
  if a < 0x8000 then zspace_write(a, v) end
end

-- BUSREQ / RESET
local function set_busreq(on) z80.busreq = (on ~= 0) end
local function set_reset(released)
  if released == 0 then
    z80.reset_asserted = true
    z80.reset()
    audio.ym_reset()
  else
    z80.reset_asserted = false
  end
end

-- ===================== VDP-порты =====================
local function vdp_read16(a)
  local r = band(a, 0x1E)
  if r < 0x04 then return vdp.read_data()
  elseif r < 0x08 then return vdp.read_status()
  elseif r < 0x10 then return vdp.read_hv() end
  return 0xFFFF
end

local function vdp_read8(a)
  local w = vdp_read16(band(a, 0xFFFFFE))
  if band(a, 1) == 0 then return rshift(w, 8) end
  return band(w, 0xFF)
end

local function vdp_write16(a, v)
  local r = band(a, 0x1E)
  if r < 0x04 then vdp.write_data(v)
  elseif r < 0x08 then vdp.write_ctrl(v)
  elseif r >= 0x10 and r < 0x18 then audio.psg_write(band(v, 0xFF)) end
end

local function vdp_write8(a, v)
  local r = band(a, 0x1F)
  if r < 0x08 then
    v = band(v, 0xFF)
    vdp_write16(band(a, 0xFFFFFE), bor(lshift(v, 8), v))     -- байт дублируется в оба байта слова
  elseif r >= 0x11 and r <= 0x17 and band(r, 1) == 1 then
    audio.psg_write(band(v, 0xFF))
  end
end

-- ===================== I/O и служебные регистры (A0xxxx-DFFFFF) =====================
local function io_read8(a)
  local hi = rshift(a, 16)
  if hi == 0xA0 then
    return z80area_read8(a)
  elseif hi == 0xA1 then
    local lo = band(a, 0xFFFF)
    if lo < 0x20 then
      if band(a, 1) == 1 then return pads.read(band(rshift(a, 1), 0xF)) end
      return 0
    elseif lo == 0x1100 then                         -- BUSREQ: bit0 = 0, если шина отдана 68000
      return z80.busreq and 0 or 1
    end
    return 0
  elseif hi >= 0xC0 then
    return vdp_read8(a)
  end
  return 0
end

local function io_read16(a)
  local hi = rshift(a, 16)
  if hi == 0xA0 then
    local b = z80area_read8(a)
    return bor(lshift(b, 8), b)
  elseif hi == 0xA1 then
    local lo = band(a, 0xFFFF)
    if lo == 0x1100 then return z80.busreq and 0 or 0x0100 end   -- bit8
    return bor(lshift(io_read8(a), 8), io_read8(a + 1))
  elseif hi >= 0xC0 then
    return vdp_read16(a)
  end
  return 0
end

local function io_write8(a, v)
  local hi = rshift(a, 16)
  if hi == 0xA0 then
    z80area_write8(a, v)
  elseif hi == 0xA1 then
    local lo = band(a, 0xFFFF)
    if lo < 0x20 then
      if band(a, 1) == 1 then pads.write(band(rshift(a, 1), 0xF), v) end
    elseif lo == 0x1100 then set_busreq(band(v, 1))
    elseif lo == 0x1200 then set_reset(band(v, 1))
    elseif lo == 0x30F1 then                         -- SRAM control
      sram_ctrl = band(v, 3); sram_update()
    elseif lo >= 0x30F3 and lo <= 0x30FF and band(lo, 1) == 1 then
      if mapper_enabled then                         -- SSF2: окна 1..7 по 512 КБ
        local slot = rshift(band(lo, 0xF) + 1, 1) - 1
        bank_base[slot] = band(band(v, 0x3F) * 0x80000, rom_mask)
      end
    end
    -- A14000 (TMSS "SEGA") и прочее игнорируем: версия в A10001 = 0 → TMSS не требуется
  elseif hi >= 0xC0 then
    vdp_write8(a, v)
  end
end

local function io_write16(a, v)
  local hi = rshift(a, 16)
  if hi == 0xA0 then
    z80area_write8(a, rshift(v, 8))                  -- слово в Z80-пространство: пишется старший байт
  elseif hi == 0xA1 then
    local lo = band(a, 0xFFFF)
    if lo == 0x1100 then set_busreq(band(rshift(v, 8), 1))
    elseif lo == 0x1200 then set_reset(band(rshift(v, 8), 1))
    else
      io_write8(a, rshift(v, 8))
      io_write8(a + 1, band(v, 0xFF))
    end
  elseif hi >= 0xC0 then
    vdp_write16(a, v)
  end
end

-- ===================== публичный доступ M68K =====================
local function read8(a)
  a = band(a, 0xFFFFFF)
  if a < 0x400000 then
    if a >= sram_lo and a <= sram_hi then return sram_rd8(a) end
    return rom[band(bank_base[rshift(a, 19)] + band(a, 0x7FFFF), rom_mask)]
  elseif a >= 0xE00000 then
    return ram[band(a, 0xFFFF)]
  end
  return io_read8(a)
end

local function read16(a)
  a = band(a, 0xFFFFFE)
  if a < 0x400000 then
    if a >= sram_lo and a <= sram_hi then
      return bor(lshift(sram_rd8(a), 8), sram_rd8(a + 1))
    end
    local i = band(bank_base[rshift(a, 19)] + band(a, 0x7FFFF), rom_mask)
    return bswap16(rom16[rshift(i, 1)])
  elseif a >= 0xE00000 then
    return bswap16(ram16[rshift(band(a, 0xFFFF), 1)])
  end
  return io_read16(a)
end

local function read32(a)
  a = band(a, 0xFFFFFE)
  return read16(a) * 65536 + read16(a + 2)
end

local function write8(a, v)
  a = band(a, 0xFFFFFF)
  if a >= 0xE00000 then
    ram[band(a, 0xFFFF)] = band(v, 0xFF)
  elseif a < 0x400000 then
    if a >= sram_lo and a <= sram_hi then sram_wr8(a, v) end   -- запись в ROM игнорируется
  else
    io_write8(a, v)
  end
end

local function write16(a, v)
  a = band(a, 0xFFFFFE)
  if a >= 0xE00000 then
    ram16[rshift(band(a, 0xFFFF), 1)] = bswap16(v)
  elseif a < 0x400000 then
    if a >= sram_lo and a <= sram_hi then
      sram_wr8(a, rshift(v, 8)); sram_wr8(a + 1, band(v, 0xFF))
    end
  else
    io_write16(a, v)
  end
end

local function write32(a, v)
  a = band(a, 0xFFFFFE)
  write16(a, rshift(v, 16))        -- rshift логический: работает и для signed int32, и для unsigned
  write16(a + 2, band(v, 0xFFFF))
end

bus.read8, bus.read16, bus.read32 = read8, read16, read32
bus.write8, bus.write16, bus.write32 = write8, write16, write32

-- Z80 → шина: окно 8000-FFFF отображает банк 68000-памяти (bank << 15)
function bus.z80_read8(a)
  a = band(a, 0xFFFF)
  if a >= 0x8000 then return read8(bor(lshift(z80.bank, 15), band(a, 0x7FFF))) end
  return zspace_read(a)
end

function bus.z80_write8(a, v)
  a = band(a, 0xFFFF)
  if a >= 0x8000 then write8(bor(lshift(z80.bank, 15), band(a, 0x7FFF)), v)
  else zspace_write(a, v) end
end

-- ===================== управление =====================
function bus.init(vdp_, z80_, pads_, audio_)
  vdp, z80, pads, audio = vdp_, z80_, pads_, audio_
end

-- Подключить ROM (buf, size, alloc, info — из rom.load)
function bus.attach_rom(buf, size, alloc, info)
  rom, rom16 = buf, ffi.cast("uint16_t*", buf)
  rom_mask, rom_size = alloc - 1, size
  mapper_enabled = size > 0x400000
  bus.rom_info = info
  sram, sram_size, sram_present = nil, 0, false
  local s = info and info.sram
  if s then
    sram_present, sram_start, sram_end, sram_mode = true, s.start, s.stop, s.mode
    sram_size = s.stop - s.start + 1
    sram = ffi.new("uint8_t[?]", sram_size)
  end
  bus.reset()
end

function bus.reset()
  ffi.fill(ram, 0x10000, 0)
  ffi.fill(z80ram, 0x2000, 0)
  for i = 0, 7 do bank_base[i] = band(i * 0x80000, rom_mask) end
  sram_ctrl = 0
  sram_update()
end

return bus
