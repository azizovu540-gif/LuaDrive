-- vdp.lua: Yamaha YM7101 (VDP)
--   * память VRAM/CRAM/VSRAM, регистры, порты данных/управления, статус, HV, HINT/VINT;
--   * DMA: 68k→VRAM/CRAM/VSRAM, VRAM Fill, VRAM Copy (выполняются мгновенно, без блокировки шины);
--   * построчный рендер: Plane B, Plane A, Window, спрайты (80 / 20 на строку), приоритеты,
--     горизонтальный скролл (весь экран / по 8 строк / по строкам), вертикальный (весь экран / по 2 тайла),
--     Shadow/Highlight, режимы H32 (256) и H40 (320), размеры плоскостей 32/64/128.
--
-- Оптимизации рендера:
--   * кэш «разжатых» тайлов dec[]: каждый пиксель = 1 байт (цвет 0..15); обновляется при записи в VRAM,
--     поэтому внутри рендера нет сдвигов/масок для извлечения нибблов;
--   * один строковый буфер lb[]: слои накладываются сразу при рисовании по правилам приоритетов
--     (бит 0x40 = высокий приоритет, 0x80 = Highlight), финальный проход — одна выборка из палитры на пиксель;
--   * буфер занятости спрайтов очищается только если на строке есть спрайты.
-- Упрощения: нет interlace, нет кэша спрайтов (таблица читается из VRAM на каждой строке),
-- нет FIFO и задержек доступа к VRAM, DMA не тратит такты процессора.
local ffi = require("ffi")
local bit = require("bit")
local bus = require("bus")
local band, bor, bxor, lshift, rshift = bit.band, bit.bor, bit.bxor, bit.lshift, bit.rshift

local read16 = bus.read16

local vdp = {}

-- ===== память VDP (FFI, без аллокаций в рантайме) =====
local vram      = ffi.new("uint8_t[0x10000]")   -- 64 КБ, слова Big-Endian (hi по чётному адресу)
local dec       = ffi.new("uint8_t[0x20000]")   -- VRAM в виде «1 пиксель = 1 байт»: dec[a*2], dec[a*2+1]
local cram      = ffi.new("uint16_t[64]")        -- 4 палитры x 16 цветов (0000BBB0GGG0RRR0)
local cram_rgba = ffi.new("uint32_t[64]")        -- обычные цвета, формат ImageData 0xAABBGGRR
local cram_sh   = ffi.new("uint32_t[64]")        -- тень (Shadow)
local cram_hl   = ffi.new("uint32_t[64]")        -- подсветка (Highlight)
local vsram     = ffi.new("uint16_t[40]")        -- 80 байт
local regs      = ffi.new("uint8_t[32]")         -- регистры 0..23
vdp.vram, vdp.cram, vdp.cram_rgba, vdp.vsram, vdp.regs = vram, cram, cram_rgba, vsram, regs

local function vram_set(a, v)
  vram[a] = v
  dec[a * 2] = rshift(v, 4)
  dec[a * 2 + 1] = band(v, 15)
end

local lut3 = ffi.new("uint8_t[8]", { 0, 52, 87, 116, 144, 172, 206, 255 })

local function pack(r, g, b) return 0xFF000000 + b * 65536 + g * 256 + r end

local function cram_write(index, w)
  w = band(w, 0x0EEE)
  cram[index] = w
  local r = lut3[band(rshift(w, 1), 7)]
  local g = lut3[band(rshift(w, 5), 7)]
  local b = lut3[band(rshift(w, 9), 7)]
  cram_rgba[index] = pack(r, g, b)
  cram_sh[index]   = pack(rshift(r, 1), rshift(g, 1), rshift(b, 1))
  cram_hl[index]   = pack(128 + rshift(r, 1), 128 + rshift(g, 1), 128 + rshift(b, 1))
end

-- ===== состояние =====
local fb = nil                       -- uint32_t* в ImageData (320x224)
local FB_W, FB_H = 320, 224

local code, addr, pending = 0, 0, false      -- командный автомат порта управления
local dma_fill_pending = false
local irq_level = 0
local hint_counter = 0
local hint_pending, vint_pending = false, false
local st_vint, st_sovr, st_coll, st_odd, st_vblank, st_hblank = false, false, false, false, false, false
local pal_mode = false
local cur_line, vcounter, hcounter = 0, 0, 0

vdp.height     = 224
vdp.lines      = 262
vdp.on_irq     = nil                 -- callback(level), ставит main (→ m68k.set_irq)
vdp.debug_pattern = true             -- тестовая картинка (main выключает её при загрузке ROM)

local function update_irq()
  local lvl = 0
  if vint_pending and band(regs[1], 0x20) ~= 0 then lvl = 6
  elseif hint_pending and band(regs[0], 0x10) ~= 0 then lvl = 4 end
  if lvl ~= irq_level then
    irq_level = lvl
    local cb = vdp.on_irq
    if cb then cb(lvl) end
  end
end

-- CPU подтверждает прерывание (вызывается из M68K)
function vdp.irq_ack(level)
  if level == 6 then vint_pending = false; st_vint = false
  elseif level == 4 then hint_pending = false end
  update_irq()
end

function vdp.set_framebuffer(ptr) fb = ptr end

function vdp.set_region(pal)
  pal_mode = pal and true or false
  vdp.lines = pal_mode and 313 or 262
end

function vdp.reset()
  ffi.fill(vram, 0x10000, 0); ffi.fill(dec, 0x20000, 0); ffi.fill(regs, 32, 0)
  ffi.fill(vsram, 80, 0)
  for i = 0, 63 do cram_write(i, 0) end
  code, addr, pending, dma_fill_pending = 0, 0, false, false
  hint_pending, vint_pending = false, false
  st_vint, st_sovr, st_coll, st_odd, st_vblank, st_hblank = false, false, false, false, false, false
  hint_counter, irq_level = 0, 0
  cur_line, vcounter, hcounter = 0, 0, 0
  vdp.height = 224
  if vdp.on_irq then vdp.on_irq(0) end
end

local function reg_write(r, v)
  if r > 23 then return end
  regs[r] = v
  if r == 0 or r == 1 then update_irq() end
end

-- ===== запись слова в текущую память по коду (общая для порта данных и DMA) =====
local function put_word(c, w)
  if c == 1 then                       -- VRAM (при нечётном адресе байты меняются местами)
    vram_set(addr, band(rshift(w, 8), 0xFF))
    vram_set(bxor(addr, 1), band(w, 0xFF))
  elseif c == 3 then                   -- CRAM
    cram_write(band(rshift(addr, 1), 0x3F), w)
  elseif c == 5 then                   -- VSRAM
    local i = band(rshift(addr, 1), 0x3F)
    if i < 40 then vsram[i] = band(w, 0x07FF) end
  end
end

local function inc_addr() addr = band(addr + regs[15], 0xFFFF) end

-- ===== DMA =====
local function dma_length()
  local len = regs[19] + regs[20] * 256
  if len == 0 then len = 0x10000 end
  return len
end

local function dma_68k()
  local len = dma_length()
  local src = regs[21] + regs[22] * 256 + band(regs[23], 0x7F) * 65536   -- адрес в словах
  local hi = band(src, 0x7F0000)
  local lo = band(src, 0xFFFF)
  local c = band(code, 0x0F)
  for _ = 1, len do
    put_word(c, read16((hi + lo) * 2))
    lo = band(lo + 1, 0xFFFF)
    inc_addr()
  end
  regs[19], regs[20] = 0, 0
  regs[21], regs[22] = band(lo, 0xFF), rshift(lo, 8)
end

local function dma_copy()
  local len = dma_length()
  local src = regs[21] + regs[22] * 256
  for _ = 1, len do
    vram_set(addr, vram[src])
    src = band(src + 1, 0xFFFF)
    inc_addr()
  end
  regs[19], regs[20] = 0, 0
  regs[21], regs[22] = band(src, 0xFF), rshift(src, 8)
end

local function dma_fill(w)
  local len = dma_length()
  local v = band(rshift(w, 8), 0xFF)
  for _ = 1, len do
    vram_set(bxor(addr, 1), v)
    inc_addr()
  end
  regs[19], regs[20] = 0, 0
end

local function dma_start()
  local t = rshift(regs[23], 6)        -- 0/1: 68k→VDP, 2: fill, 3: copy
  if t < 2 then dma_68k()
  elseif t == 2 then dma_fill_pending = true
  else dma_copy() end
end

-- ===== порт управления (0xC00004) =====
function vdp.write_ctrl(w)
  if pending then
    addr = bor(band(addr, 0x3FFF), lshift(band(w, 3), 14))
    code = bor(band(code, 3), band(rshift(w, 2), 0x3C))
    pending = false
    if band(code, 0x20) ~= 0 and band(regs[1], 0x10) ~= 0 then dma_start() end
  else
    if band(w, 0xC000) == 0x8000 then
      reg_write(band(rshift(w, 8), 0x1F), band(w, 0xFF))
    else
      pending = true
    end
    addr = bor(band(addr, 0xC000), band(w, 0x3FFF))
    code = bor(band(code, 0x3C), band(rshift(w, 14), 3))
  end
end

-- ===== порт данных (0xC00000) =====
function vdp.write_data(w)
  pending = false
  put_word(band(code, 0x0F), w)
  inc_addr()
  if dma_fill_pending then
    dma_fill_pending = false
    dma_fill(w)
  end
end

function vdp.read_data()
  pending = false
  local c, v = band(code, 0x0F), 0
  if c == 0 then
    local a = band(addr, 0xFFFE)
    v = bor(lshift(vram[a], 8), vram[a + 1])
  elseif c == 8 then
    v = cram[band(rshift(addr, 1), 0x3F)]
  elseif c == 4 then
    local i = band(rshift(addr, 1), 0x3F)
    if i < 40 then v = vsram[i] end
  end
  inc_addr()
  return v
end

-- ===== статус (0xC00004) =====
function vdp.read_status()
  pending = false
  local s = 0x3600                                  -- FIFO empty + фиксированные биты; DMA всегда «завершён»
  if st_vint   then s = bor(s, 0x80) end
  if st_sovr   then s = bor(s, 0x40) end
  if st_coll   then s = bor(s, 0x20) end
  if st_odd    then s = bor(s, 0x10) end
  if st_vblank or band(regs[1], 0x40) == 0 then s = bor(s, 0x08) end
  if st_hblank then s = bor(s, 0x04) end
  if pal_mode  then s = bor(s, 0x01) end
  st_sovr, st_coll = false, false
  return s
end

-- HV-счётчик: H пока грубый (0 / 0xB0)
function vdp.read_hv()
  return bor(lshift(vcounter, 8), hcounter)
end

-- ===== тайминг (вызывается из main) =====
function vdp.begin_frame()
  if band(regs[12], 0x06) ~= 0 then st_odd = not st_odd else st_odd = false end
end

function vdp.begin_line(line)
  cur_line = line
  vdp.height = (pal_mode and band(regs[1], 0x08) ~= 0) and 240 or 224
  st_hblank = false
  hcounter = 0
  if line == 0 then
    st_vblank = false
    st_vint = false
  elseif line == vdp.height then
    st_vblank = true
  end
  if pal_mode then
    vcounter = (line <= 0x102) and band(line, 0xFF) or band(line - 57, 0xFF)
  else
    vcounter = (line <= 0xEA) and line or (line - 6)
  end
end

function vdp.enter_hblank(line)
  st_hblank = true
  hcounter = 0xB0
  if line <= vdp.height then
    hint_counter = hint_counter - 1
    if hint_counter < 0 then
      hint_counter = regs[10]
      hint_pending = true
      update_irq()
    end
  else
    hint_counter = regs[10]
  end
  if line == vdp.height then
    vint_pending = true
    st_vint = true
    update_irq()
  end
end

-- ===================== рендер =====================
-- lb[x]: bits 0-5 = индекс палитры (pal*16+цвет), 0x40 = высокий приоритет, 0x80 = Highlight (только S/H)
local lb  = ffi.new("uint8_t[352]")
local occ = ffi.new("uint8_t[352]")                -- занятость пикселей спрайтами (коллизии, порядок)
local sel = ffi.new("int32_t[24]")                 -- адреса выбранных спрайтов в VRAM

-- Нижний слой (Plane B): прозрачные пиксели = фон bdi
local function blit_b(x, e, py, off, n, bdi)
  if band(e, 0x1000) ~= 0 then py = 7 - py end
  local base = band(e, 0x7FF) * 64 + py * 8
  local flag = band(rshift(e, 9), 0x70)
  if band(e, 0x800) ~= 0 then
    local b = base + 7 - off
    for i = 0, n - 1 do
      local c = dec[b - i]
      if c ~= 0 then lb[x + i] = flag + c else lb[x + i] = bdi end
    end
  else
    local b = base + off
    for i = 0, n - 1 do
      local c = dec[b + i]
      if c ~= 0 then lb[x + i] = flag + c else lb[x + i] = bdi end
    end
  end
end

-- Верхний слой (Plane A / Window): перекрывает B, кроме «низкий A над высоким B»
local function blit_a(x, e, py, off, n)
  if band(e, 0x1000) ~= 0 then py = 7 - py end
  local base = band(e, 0x7FF) * 64 + py * 8
  local flag = band(rshift(e, 9), 0x70)
  local hi = band(flag, 0x40) ~= 0
  if band(e, 0x800) ~= 0 then
    local b = base + 7 - off
    for i = 0, n - 1 do
      local c = dec[b - i]
      if c ~= 0 and (hi or band(lb[x + i], 0x40) == 0) then lb[x + i] = flag + c end
    end
  else
    local b = base + off
    for i = 0, n - 1 do
      local c = dec[b + i]
      if c ~= 0 and (hi or band(lb[x + i], 0x40) == 0) then lb[x + i] = flag + c end
    end
  end
end

-- Плоскость на отрезке [x0, x1): vsi = 0 для A, 1 для B
local function plane_line(x0, x1, nt, cw, ch, hs, vsi, line, is_b, bdi)
  local cwm = cw - 1
  local px = band(x0 - hs, cw * 8 - 1)
  local cell = rshift(px, 3)
  local off = band(px, 7)
  local vmode = band(regs[11], 4) ~= 0
  local vsfull = vsram[vsi]
  local ymask = ch * 8 - 1
  local x = x0
  while x < x1 do
    local vs = vsfull
    if vmode then vs = vsram[band(rshift(x, 4), 0x1F) * 2 + vsi] end
    local y = band(line + vs, ymask)
    local a = band(nt + (rshift(y, 3) * cw + cell) * 2, 0xFFFE)
    local e = lshift(vram[a], 8) + vram[a + 1]
    local n = 8 - off
    if x + n > x1 then n = x1 - x end
    if is_b then blit_b(x, e, band(y, 7), off, n, bdi)
    else blit_a(x, e, band(y, 7), off, n) end
    x = x + n
    cell = band(cell + 1, cwm)
    off = 0
  end
end

-- Window plane на отрезке [x0, x1) (выровнен по тайлам)
local function window_line(x0, x1, width, line)
  local nt = lshift(band(regs[3], width == 320 and 0x3C or 0x3E), 10)
  local wc = (width == 320) and 64 or 32
  local row = rshift(line, 3)
  local py = band(line, 7)
  for cell = rshift(x0, 3), rshift(x1, 3) - 1 do
    local a = band(nt + (row * wc + cell) * 2, 0xFFFE)
    blit_a(cell * 8, lshift(vram[a], 8) + vram[a + 1], py, 0, 8)
  end
end

-- Спрайты строки рисуются прямо в lb
local function sprites_line(line, width, sh)
  local h40 = (width == 320)
  local maxspr, maxline = h40 and 80 or 64, h40 and 20 or 16
  local sat = lshift(band(regs[5], h40 and 0x7E or 0x7F), 9)
  local cnt, n, idx = 0, 0, 0
  repeat
    local a = band(sat + idx * 8, 0xFFFF)
    local y = band(lshift(vram[a], 8) + vram[a + 1], 0x3FF) - 128
    local h = band(vram[a + 2], 3) + 1
    local sy = line - y
    if sy >= 0 and sy < h * 8 then
      if cnt >= maxline then st_sovr = true; break end
      sel[cnt] = a
      cnt = cnt + 1
    end
    idx = band(vram[a + 3], 0x7F)
    n = n + 1
  until idx == 0 or n >= maxspr
  if cnt == 0 then return end

  ffi.fill(occ, 352, 0)
  for k = 0, cnt - 1 do
    local a = sel[k]
    local y = band(lshift(vram[a], 8) + vram[a + 1], 0x3FF) - 128
    local w = band(rshift(vram[a + 2], 2), 3) + 1
    local h = band(vram[a + 2], 3) + 1
    local w2 = lshift(vram[a + 4], 8) + vram[a + 5]
    local x = band(lshift(vram[a + 6], 8) + vram[a + 7], 0x1FF) - 128
    if x == -128 and k > 0 then break end          -- спрайт с X=0 маскирует остальные на строке
    local sy = line - y
    local hf = band(w2, 0x800) ~= 0
    if band(w2, 0x1000) ~= 0 then sy = h * 8 - 1 - sy end
    local row, py = rshift(sy, 3), band(sy, 7)
    local flag = band(rshift(w2, 9), 0x70)
    local hi = band(flag, 0x40) ~= 0
    local tile = band(w2, 0x7FF)
    for c = 0, w - 1 do
      local cc = hf and (w - 1 - c) or c
      local base = band(tile + cc * h + row, 0x7FF) * 64 + py * 8
      local sx0 = x + c * 8
      if sx0 > -8 and sx0 < width then
        local lo = 0
        if sx0 < 0 then lo = -sx0 end
        local hx = 7
        if sx0 + 7 >= width then hx = width - 1 - sx0 end
        for px = lo, hx do
          local col
          if hf then col = dec[base + 7 - px] else col = dec[base + px] end
          if col ~= 0 then
            local sx = sx0 + px
            if occ[sx] ~= 0 then
              st_coll = true
            else
              occ[sx] = 1
              local v = flag + col
              if sh and band(v, 0x3F) == 0x3E then            -- оператор Highlight
                local cur = lb[sx]
                if band(cur, 0x40) == 0 then lb[sx] = bor(cur, 0x40) else lb[sx] = bor(cur, 0x80) end
              elseif sh and band(v, 0x3F) == 0x3F then        -- оператор Shadow
                lb[sx] = band(lb[sx], 0x3F)
              elseif hi or band(lb[sx], 0x40) == 0 then
                lb[sx] = v
              end
            end
          end
        end
      end
    end
  end
end

local bars = ffi.new("uint32_t[8]", {
  0xFFFFFFFF, 0xFF00FFFF, 0xFFFFFF00, 0xFF00FF00,
  0xFFFF00FF, 0xFF0000FF, 0xFFFF0000, 0xFF000000 })

function vdp.render_line(line)
  if fb == nil or line >= FB_H then return end
  local base = line * FB_W

  if vdp.debug_pattern then
    if line < 192 then
      for x = 0, 319 do fb[base + x] = bars[(x - x % 40) / 40] end
    else
      local g = (line - 192) * 8
      local px = 0xFF000000 + g * 65536 + g * 256 + g
      for x = 0, 319 do fb[base + x] = px end
    end
    return
  end

  local bdi = band(regs[7], 0x3F)
  local bdc = cram_rgba[bdi]
  local width = (band(regs[12], 1) ~= 0) and 320 or 256
  local xoff = (320 - width) / 2

  if xoff > 0 then
    for x = 0, xoff - 1 do fb[base + x] = bdc; fb[base + 320 - 1 - x] = bdc end
  end

  if band(regs[1], 0x40) == 0 then                 -- дисплей выключен: только фон
    for x = 0, width - 1 do fb[base + xoff + x] = bdc end
    return
  end

  -- размеры плоскостей
  local r16 = regs[16]
  local cw = band(r16, 3);            cw = (cw == 1) and 64 or ((cw == 3) and 128 or 32)
  local ch = band(rshift(r16, 4), 3); ch = (ch == 1) and 64 or ((ch == 3) and 128 or 32)

  -- горизонтальный скролл
  local hsb = lshift(band(regs[13], 0x3F), 10)
  local hmode = band(regs[11], 3)
  local ho = 0
  if hmode == 2 then ho = band(line, 0xFFF8) * 4
  elseif hmode == 3 then ho = line * 4 end
  local ha = band(hsb + ho, 0xFFFC)
  local hsA = band(lshift(vram[ha], 8) + vram[ha + 1], 0x3FF)
  local hsB = band(lshift(vram[ha + 2], 8) + vram[ha + 3], 0x3FF)

  -- окно
  local wv = band(regs[18], 0x1F) * 8
  local below = band(regs[18], 0x80) ~= 0
  local hp = band(regs[17], 0x1F) * 16
  if hp > width then hp = width end
  local wx0, wx1 = 0, 0
  if (below and line >= wv) or ((not below) and line < wv) then
    wx0, wx1 = 0, width
  elseif band(regs[17], 0x80) ~= 0 then
    wx0, wx1 = hp, width
  else
    wx0, wx1 = 0, hp
  end
  local a0, a1 = 0, width                          -- где рисуется Plane A (вне окна)
  if wx1 > wx0 then
    if wx0 == 0 then a0 = wx1 else a1 = wx0 end
  end

  plane_line(0, width, lshift(band(regs[4], 7), 13), cw, ch, hsB, 1, line, true, bdi)
  if a1 > a0 then plane_line(a0, a1, lshift(band(regs[2], 0x38), 10), cw, ch, hsA, 0, line, false, bdi) end
  if wx1 > wx0 then window_line(wx0, wx1, width, line) end

  local sh = band(regs[12], 8) ~= 0
  sprites_line(line, width, sh)

  -- финальный проход: lb → framebuffer
  local o = base + xoff
  if not sh then
    for x = 0, width - 1 do
      fb[o + x] = cram_rgba[band(lb[x], 0x3F)]
    end
  else
    for x = 0, width - 1 do
      local v = lb[x]
      local i = band(v, 0x3F)
      if band(v, 0x80) ~= 0 then fb[o + x] = cram_hl[i]
      elseif band(v, 0x40) ~= 0 then fb[o + x] = cram_rgba[i]
      else fb[o + x] = cram_sh[i] end
    end
  end
end

return vdp
