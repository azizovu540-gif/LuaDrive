-- z80.lua: Zilog Z80 (Этап 5) + состояние BUSREQ/RESET/банк-регистр
--
-- Реализованы все документированные инструкции (основной набор, CB, ED, DD/FD, DDCB/FDCB), флаги включая
-- Y/X, прерывание IM1 (на Mega Drive используется оно), IM2, HALT, задержка EI на одну инструкцию.
-- Недокументированные IXH/IXL и «зеркальные» ED-опкоды не поддерживаются (ED мусор = NOP).
-- Порты ввода-вывода на Mega Drive не подключены: IN возвращает 0xFF, OUT игнорируется.
-- Регистры B,C,D,E,H,L,A лежат в ffi-массиве R[0..7] (индекс 6 зарезервирован под (HL)), поэтому
-- декодирование по полям опкода работает без таблиц замыканий.
local ffi = require("ffi")
local bit = require("bit")
local bus = require("bus")
local band, bor, bxor, lshift, rshift = bit.band, bit.bor, bit.bxor, bit.lshift, bit.rshift

local z80 = {}

z80.busreq          = false   -- 68000 захватил шину (0xA11100)
z80.reset_asserted  = true    -- линия RESET (0xA11200)
z80.bank            = 0       -- 9-битный банк-регистр окна 0x8000-0xFFFF
z80.irq_line        = false   -- линия INT (main поднимает её на время VBlank)

local rd, wr = bus.z80_read8, bus.z80_write8

-- ===================== состояние =====================
local R  = ffi.new("uint8_t[8]")       -- B C D E H L - A
local R2 = ffi.new("uint8_t[8]")       -- теневые
local X  = ffi.new("uint16_t[2]")      -- IX, IY
local f, f2 = 0xFF, 0xFF
local pc, sp = 0, 0xFFFF
local ri, rr = 0, 0                    -- регистры I и R
local iff1, iff2, im = false, false, 0
local halted, ei_flag = false, false
local cyc = 0

-- ===================== флаги =====================
local sz53  = ffi.new("uint8_t[256]")
local sz53p = ffi.new("uint8_t[256]")
for i = 0, 255 do
  local v = band(i, 0xA8)
  if i == 0 then v = v + 0x40 end
  sz53[i] = v
  local p, n = 4, i
  while n ~= 0 do if band(n, 1) == 1 then p = 4 - p end; n = rshift(n, 1) end
  sz53p[i] = v + p
end

local CYC = ffi.new("uint8_t[256]")
do
  local row = {
    -- 0x00
    4,10,7,6,4,4,7,4, 4,11,7,6,4,4,7,4,
    8,10,7,6,4,4,7,4, 12,11,7,6,4,4,7,4,
    7,10,16,6,4,4,7,4, 7,11,16,6,4,4,7,4,
    7,10,13,6,11,11,10,4, 7,11,13,6,4,4,7,4,
  }
  for i = 0, 63 do CYC[i] = row[i + 1] end
  for op = 0x40, 0xBF do
    local c = 4
    if op >= 0x80 then
      if band(op, 7) == 6 then c = 7 end
    else
      if op == 0x76 then c = 4
      elseif band(op, 7) == 6 or band(rshift(op, 3), 7) == 6 then c = 7 end
    end
    CYC[op] = c
  end
  local hi = {
    5,10,10,10,10,11,7,11, 5,10,10,0,10,17,7,11,
    5,10,10,11,10,11,7,11, 5,4,10,11,10,4,7,11,
    5,10,10,19,10,11,7,11, 5,4,10,4,10,4,7,11,
    5,10,10,4,10,11,7,11, 5,6,10,4,10,4,7,11,
  }
  for i = 0, 63 do CYC[0xC0 + i] = hi[i + 1] end
end

-- ===================== память и стек =====================
local function rd16(a) return rd(a) + rd(a + 1) * 256 end
local function wr16(a, v) wr(a, band(v, 255)); wr(a + 1, rshift(v, 8)) end
local function fetch() local v = rd(pc); pc = band(pc + 1, 0xFFFF); return v end
local function fetch16() local lo = rd(pc); local hi = rd(pc + 1); pc = band(pc + 2, 0xFFFF); return lo + hi * 256 end
local function push(v)
  sp = band(sp - 1, 0xFFFF); wr(sp, rshift(v, 8))
  sp = band(sp - 1, 0xFFFF); wr(sp, band(v, 255))
end
local function pop()
  local lo = rd(sp); sp = band(sp + 1, 0xFFFF)
  local hi = rd(sp); sp = band(sp + 1, 0xFFFF)
  return lo + hi * 256
end
local function sext8(v) if v >= 128 then return v - 256 end return v end

local function get_hl() return R[4] * 256 + R[5] end
local function set_hl(v) R[4] = rshift(v, 8); R[5] = band(v, 255) end

local function get_rr(p)       -- 0 BC, 1 DE, 2 HL, 3 SP
  if p == 0 then return R[0] * 256 + R[1]
  elseif p == 1 then return R[2] * 256 + R[3]
  elseif p == 2 then return R[4] * 256 + R[5] end
  return sp
end
local function set_rr(p, v)
  if p == 0 then R[0] = rshift(v, 8); R[1] = band(v, 255)
  elseif p == 1 then R[2] = rshift(v, 8); R[3] = band(v, 255)
  elseif p == 2 then R[4] = rshift(v, 8); R[5] = band(v, 255)
  else sp = v end
end

local function get8(r) if r == 6 then return rd(get_hl()) end return R[r] end
local function set8(r, v) if r == 6 then wr(get_hl(), v) else R[r] = v end end

-- ===================== АЛУ =====================
local function alu(op, v)
  local a = R[7]
  if op == 0 or op == 1 then
    local c = (op == 1) and band(f, 1) or 0
    local res = a + v + c
    local r8 = band(res, 255)
    f = sz53[r8] + band(bxor(bxor(a, v), res), 0x10)
        + ((band(band(bxor(a, res), bxor(v, res)), 0x80) ~= 0) and 4 or 0)
        + ((res > 255) and 1 or 0)
    R[7] = r8
  elseif op == 2 or op == 3 or op == 7 then
    local c = (op == 3) and band(f, 1) or 0
    local res = a - v - c
    local r8 = band(res, 255)
    local fl = band(bxor(bxor(a, v), res), 0x10)
        + ((band(band(bxor(a, v), bxor(a, res)), 0x80) ~= 0) and 4 or 0)
        + 2 + ((res < 0) and 1 or 0)
    if op == 7 then
      f = band(sz53[r8], 0xC0) + band(v, 0x28) + fl
    else
      f = sz53[r8] + fl; R[7] = r8
    end
  elseif op == 4 then
    local r8 = band(a, v); f = sz53p[r8] + 0x10; R[7] = r8
  elseif op == 5 then
    local r8 = bxor(a, v); f = sz53p[r8]; R[7] = r8
  else
    local r8 = bor(a, v); f = sz53p[r8]; R[7] = r8
  end
end

local function inc8(v)
  local r = band(v + 1, 255)
  f = band(f, 1) + sz53[r] + ((band(v, 15) == 15) and 0x10 or 0) + ((v == 0x7F) and 4 or 0)
  return r
end
local function dec8(v)
  local r = band(v - 1, 255)
  f = band(f, 1) + sz53[r] + ((band(v, 15) == 0) and 0x10 or 0) + ((v == 0x80) and 4 or 0) + 2
  return r
end

local function add16(a, b)
  local res = a + b
  f = band(f, 0xC4) + band(rshift(res, 8), 0x28)
      + band(rshift(bxor(bxor(a, b), res), 8), 0x10) + ((res > 0xFFFF) and 1 or 0)
  return band(res, 0xFFFF)
end
local function adc16(a, b)
  local res = a + b + band(f, 1)
  local r = band(res, 0xFFFF)
  f = band(rshift(r, 8), 0xA8) + ((r == 0) and 0x40 or 0)
      + band(rshift(bxor(bxor(a, b), res), 8), 0x10)
      + ((band(band(bxor(a, r), bxor(b, r)), 0x8000) ~= 0) and 4 or 0)
      + ((res > 0xFFFF) and 1 or 0)
  return r
end
local function sbc16(a, b)
  local res = a - b - band(f, 1)
  local r = band(res, 0xFFFF)
  f = band(rshift(r, 8), 0xA8) + ((r == 0) and 0x40 or 0)
      + band(rshift(bxor(bxor(a, b), res), 8), 0x10)
      + ((band(band(bxor(a, b), bxor(a, r)), 0x8000) ~= 0) and 4 or 0)
      + 2 + ((res < 0) and 1 or 0)
  return r
end

local cond
cond = function(y)
  local c = rshift(y, 1)
  local t
  if c == 0 then t = band(f, 0x40) ~= 0
  elseif c == 1 then t = band(f, 1) ~= 0
  elseif c == 2 then t = band(f, 4) ~= 0
  else t = band(f, 0x80) ~= 0 end
  if band(y, 1) == 0 then return not t end
  return t
end

-- Сдвиги/ротации CB: kind 0 RLC,1 RRC,2 RL,3 RR,4 SLA,5 SRA,6 SLL,7 SRL
local function rot(kind, v)
  local c, r
  if kind == 0 then c = rshift(v, 7); r = band(bor(lshift(v, 1), c), 255)
  elseif kind == 1 then c = band(v, 1); r = bor(rshift(v, 1), lshift(c, 7))
  elseif kind == 2 then c = rshift(v, 7); r = band(bor(lshift(v, 1), band(f, 1)), 255)
  elseif kind == 3 then c = band(v, 1); r = bor(rshift(v, 1), lshift(band(f, 1), 7))
  elseif kind == 4 then c = rshift(v, 7); r = band(lshift(v, 1), 255)
  elseif kind == 5 then c = band(v, 1); r = bor(rshift(v, 1), band(v, 0x80))
  elseif kind == 6 then c = rshift(v, 7); r = band(bor(lshift(v, 1), 1), 255)
  else c = band(v, 1); r = rshift(v, 1) end
  f = sz53p[r] + c
  return r
end

local function daa()
  local a, c, h, n = R[7], band(f, 1), band(f, 0x10), band(f, 2)
  local corr = 0
  if h ~= 0 or band(a, 15) > 9 then corr = 6 end
  if c ~= 0 or a > 0x99 then corr = bor(corr, 0x60); c = 1 end
  local nh
  if n ~= 0 then
    nh = (h ~= 0 and band(a, 15) < 6) and 0x10 or 0
    a = band(a - corr, 255)
  else
    nh = (band(a, 15) > 9) and 0x10 or 0
    a = band(a + corr, 255)
  end
  R[7] = a
  f = sz53p[a] + n + nh + c
end

-- ===================== префикс CB =====================
local function do_cb(op, v)         -- возвращает новое значение (или v для BIT), обновляет флаги
  local x, y = rshift(op, 6), band(rshift(op, 3), 7)
  if x == 0 then return rot(y, v)
  elseif x == 1 then
    local b = band(v, lshift(1, y))
    f = band(f, 1) + 0x10 + band(v, 0x28)
    if b == 0 then f = f + 0x44 elseif y == 7 then f = f + 0x80 end
    return v
  elseif x == 2 then return band(v, 255 - lshift(1, y))
  end
  return bor(v, lshift(1, y))
end

local function exec_cb()
  local op = fetch()
  rr = rr + 1
  local z = band(op, 7)
  if z == 6 then
    local a = get_hl()
    local v = rd(a)
    local r = do_cb(op, v)
    if rshift(op, 6) ~= 1 then wr(a, r); cyc = cyc + 15 else cyc = cyc + 12 end
  else
    local r = do_cb(op, R[z])
    if rshift(op, 6) ~= 1 then R[z] = r end
    cyc = cyc + 8
  end
end

-- ===================== префикс ED =====================
local function block_op(y, z)
  local rep = (y >= 6)
  local dec = (band(y, 1) == 1)
  local hl = get_hl()
  if z == 0 then                                   -- LDI/LDD/LDIR/LDDR
    local v = rd(hl)
    local de = R[2] * 256 + R[3]
    wr(de, v)
    local bc = band(R[0] * 256 + R[1] - 1, 0xFFFF)
    R[0] = rshift(bc, 8); R[1] = band(bc, 255)
    if dec then hl = band(hl - 1, 0xFFFF); de = band(de - 1, 0xFFFF)
    else hl = band(hl + 1, 0xFFFF); de = band(de + 1, 0xFFFF) end
    set_hl(hl); R[2] = rshift(de, 8); R[3] = band(de, 255)
    local n = band(v + R[7], 255)
    f = band(f, 0xC1) + ((bc ~= 0) and 4 or 0) + band(n, 8) + lshift(band(n, 2), 4)
    if rep and bc ~= 0 then pc = band(pc - 2, 0xFFFF); cyc = cyc + 21 else cyc = cyc + 16 end
  elseif z == 1 then                               -- CPI/CPD/CPIR/CPDR
    local v = rd(hl)
    local res = R[7] - v
    local r8 = band(res, 255)
    local h = band(bxor(bxor(R[7], v), res), 0x10)
    local bc = band(R[0] * 256 + R[1] - 1, 0xFFFF)
    R[0] = rshift(bc, 8); R[1] = band(bc, 255)
    if dec then hl = band(hl - 1, 0xFFFF) else hl = band(hl + 1, 0xFFFF) end
    set_hl(hl)
    local n = r8 - ((h ~= 0) and 1 or 0)
    f = band(f, 1) + 2 + band(r8, 0x80) + ((r8 == 0) and 0x40 or 0) + h + ((bc ~= 0) and 4 or 0)
        + band(n, 8) + lshift(band(n, 2), 4)
    if rep and bc ~= 0 and r8 ~= 0 then pc = band(pc - 2, 0xFFFF); cyc = cyc + 21 else cyc = cyc + 16 end
  elseif z == 2 then                               -- INI/IND/INIR/INDR (порты не подключены)
    wr(hl, 0xFF)
    if dec then hl = band(hl - 1, 0xFFFF) else hl = band(hl + 1, 0xFFFF) end
    set_hl(hl)
    R[0] = band(R[0] - 1, 255)
    f = sz53[R[0]] + 2
    if rep and R[0] ~= 0 then pc = band(pc - 2, 0xFFFF); cyc = cyc + 21 else cyc = cyc + 16 end
  else                                             -- OUTI/OUTD/OTIR/OTDR
    rd(hl)
    if dec then hl = band(hl - 1, 0xFFFF) else hl = band(hl + 1, 0xFFFF) end
    set_hl(hl)
    R[0] = band(R[0] - 1, 255)
    f = sz53[R[0]] + 2
    if rep and R[0] ~= 0 then pc = band(pc - 2, 0xFFFF); cyc = cyc + 21 else cyc = cyc + 16 end
  end
end

local function exec_ed()
  local op = fetch()
  rr = rr + 1
  local x, y, z = rshift(op, 6), band(rshift(op, 3), 7), band(op, 7)
  local p, q = rshift(y, 1), band(y, 1)
  if x == 1 then
    if z == 0 then                                 -- IN r,(C)
      if y ~= 6 then R[y] = 0xFF end
      f = band(f, 1) + sz53p[0xFF]
      cyc = cyc + 12
    elseif z == 1 then cyc = cyc + 12              -- OUT (C),r
    elseif z == 2 then
      local hl = get_hl()
      if q == 0 then set_hl(sbc16(hl, get_rr(p))) else set_hl(adc16(hl, get_rr(p))) end
      cyc = cyc + 15
    elseif z == 3 then
      local a = fetch16()
      if q == 0 then wr16(a, get_rr(p)) else set_rr(p, rd16(a)) end
      cyc = cyc + 20
    elseif z == 4 then                             -- NEG
      local a = R[7]
      R[7] = 0
      alu(2, a)
      cyc = cyc + 8
    elseif z == 5 then                             -- RETN / RETI
      pc = pop(); iff1 = iff2
      cyc = cyc + 14
    elseif z == 6 then
      if y == 2 or y == 6 then im = 1 elseif y == 3 or y == 7 then im = 2 else im = 0 end
      cyc = cyc + 8
    else
      if y == 0 then ri = R[7]; cyc = cyc + 9
      elseif y == 1 then rr = R[7]; cyc = cyc + 9
      elseif y == 2 then
        R[7] = ri
        f = band(f, 1) + sz53[ri] + (iff2 and 4 or 0)
        cyc = cyc + 9
      elseif y == 3 then
        R[7] = band(rr, 255)
        f = band(f, 1) + sz53[R[7]] + (iff2 and 4 or 0)
        cyc = cyc + 9
      elseif y == 4 then                           -- RRD
        local hl = get_hl()
        local m = rd(hl)
        local a = R[7]
        wr(hl, bor(lshift(band(a, 15), 4), rshift(m, 4)))
        R[7] = bor(band(a, 0xF0), band(m, 15))
        f = band(f, 1) + sz53p[R[7]]
        cyc = cyc + 18
      elseif y == 5 then                           -- RLD
        local hl = get_hl()
        local m = rd(hl)
        local a = R[7]
        wr(hl, bor(band(lshift(m, 4), 0xF0), band(a, 15)))
        R[7] = bor(band(a, 0xF0), rshift(m, 4))
        f = band(f, 1) + sz53p[R[7]]
        cyc = cyc + 18
      else cyc = cyc + 8 end
    end
  elseif x == 2 and y >= 4 and z <= 3 then
    block_op(y, z)
  else
    cyc = cyc + 8                                  -- неизвестный ED = NOP
  end
end

-- ===================== основной набор =====================
local function exec_x0(op)
  local y, z = band(rshift(op, 3), 7), band(op, 7)
  local p, q = rshift(y, 1), band(y, 1)
  if z == 0 then
    if y == 0 then return
    elseif y == 1 then
      local t = R[7]; R[7] = R2[7]; R2[7] = t
      t = f; f = f2; f2 = t
    elseif y == 2 then                             -- DJNZ
      local d = sext8(fetch())
      R[0] = band(R[0] - 1, 255)
      if R[0] ~= 0 then pc = band(pc + d, 0xFFFF); cyc = cyc + 5 end
    elseif y == 3 then
      local d = sext8(fetch())
      pc = band(pc + d, 0xFFFF)
    else
      local d = sext8(fetch())
      if cond(y - 4) then pc = band(pc + d, 0xFFFF); cyc = cyc + 5 end
    end
  elseif z == 1 then
    if q == 0 then set_rr(p, fetch16())
    else set_hl(add16(get_hl(), get_rr(p))) end
  elseif z == 2 then
    if y == 0 then wr(R[0] * 256 + R[1], R[7])
    elseif y == 1 then R[7] = rd(R[0] * 256 + R[1])
    elseif y == 2 then wr(R[2] * 256 + R[3], R[7])
    elseif y == 3 then R[7] = rd(R[2] * 256 + R[3])
    elseif y == 4 then wr16(fetch16(), get_hl())
    elseif y == 5 then set_hl(rd16(fetch16()))
    elseif y == 6 then wr(fetch16(), R[7])
    else R[7] = rd(fetch16()) end
  elseif z == 3 then
    set_rr(p, band(get_rr(p) + ((q == 0) and 1 or -1), 0xFFFF))
  elseif z == 4 then
    if y == 6 then local a = get_hl(); wr(a, inc8(rd(a)))
    else R[y] = inc8(R[y]) end
  elseif z == 5 then
    if y == 6 then local a = get_hl(); wr(a, dec8(rd(a)))
    else R[y] = dec8(R[y]) end
  elseif z == 6 then
    local n = fetch()
    if y == 6 then wr(get_hl(), n) else R[y] = n end
  else
    local a = R[7]
    if y == 0 then
      local c = rshift(a, 7); a = band(bor(lshift(a, 1), c), 255)
      R[7] = a; f = band(f, 0xC4) + band(a, 0x28) + c
    elseif y == 1 then
      local c = band(a, 1); a = bor(rshift(a, 1), lshift(c, 7))
      R[7] = a; f = band(f, 0xC4) + band(a, 0x28) + c
    elseif y == 2 then
      local c = rshift(a, 7); a = band(bor(lshift(a, 1), band(f, 1)), 255)
      R[7] = a; f = band(f, 0xC4) + band(a, 0x28) + c
    elseif y == 3 then
      local c = band(a, 1); a = bor(rshift(a, 1), lshift(band(f, 1), 7))
      R[7] = a; f = band(f, 0xC4) + band(a, 0x28) + c
    elseif y == 4 then daa()
    elseif y == 5 then
      a = bxor(a, 255); R[7] = a
      f = band(f, 0xC5) + 0x12 + band(a, 0x28)
    elseif y == 6 then f = band(f, 0xC4) + band(a, 0x28) + 1
    else
      local c = band(f, 1)
      f = band(f, 0xC4) + band(a, 0x28) + lshift(c, 4) + (1 - c)
    end
  end
end

local function exec_x3(op)
  local y, z = band(rshift(op, 3), 7), band(op, 7)
  local p, q = rshift(y, 1), band(y, 1)
  if z == 0 then
    if cond(y) then pc = pop(); cyc = cyc + 6 end
  elseif z == 1 then
    if q == 0 then
      local v = pop()
      if p == 0 then R[0] = rshift(v, 8); R[1] = band(v, 255)
      elseif p == 1 then R[2] = rshift(v, 8); R[3] = band(v, 255)
      elseif p == 2 then set_hl(v)
      else R[7] = rshift(v, 8); f = band(v, 255) end
    else
      if p == 0 then pc = pop()
      elseif p == 1 then
        for i = 0, 5 do local t = R[i]; R[i] = R2[i]; R2[i] = t end
      elseif p == 2 then pc = get_hl()
      else sp = get_hl() end
    end
  elseif z == 2 then
    local a = fetch16()
    if cond(y) then pc = a end
  elseif z == 3 then
    if y == 0 then pc = fetch16()
    elseif y == 1 then exec_cb()
    elseif y == 2 then fetch()                     -- OUT (n),A
    elseif y == 3 then fetch(); R[7] = 0xFF        -- IN A,(n)
    elseif y == 4 then
      local v = rd16(sp)
      wr16(sp, get_hl()); set_hl(v)
    elseif y == 5 then
      local d, e, h, l = R[2], R[3], R[4], R[5]
      R[2], R[3], R[4], R[5] = h, l, d, e
    elseif y == 6 then iff1 = false; iff2 = false
    else iff1 = true; iff2 = true; ei_flag = true end
  elseif z == 4 then
    local a = fetch16()
    if cond(y) then push(pc); pc = a; cyc = cyc + 7 end
  elseif z == 5 then
    if q == 0 then
      local v
      if p == 0 then v = R[0] * 256 + R[1]
      elseif p == 1 then v = R[2] * 256 + R[3]
      elseif p == 2 then v = get_hl()
      else v = R[7] * 256 + f end
      push(v)
    else
      local a = fetch16()
      push(pc); pc = a
    end
  elseif z == 6 then
    alu(y, fetch())
  else
    push(pc); pc = y * 8
  end
end

-- ===================== префиксы DD / FD =====================
local function exec_index(w)
  local op = fetch()
  rr = rr + 1
  local c = 0
  if op == 0x21 then X[w] = fetch16(); cyc = cyc + 14
  elseif op == 0x22 then wr16(fetch16(), X[w]); cyc = cyc + 20
  elseif op == 0x2A then X[w] = rd16(fetch16()); cyc = cyc + 20
  elseif op == 0x23 then X[w] = band(X[w] + 1, 0xFFFF); cyc = cyc + 10
  elseif op == 0x2B then X[w] = band(X[w] - 1, 0xFFFF); cyc = cyc + 10
  elseif op == 0x09 or op == 0x19 or op == 0x29 or op == 0x39 then
    local p = rshift(op, 4)
    local v
    if p == 2 then v = X[w] else v = get_rr(p) end
    X[w] = add16(X[w], v); cyc = cyc + 15
  elseif op == 0x34 then
    local a = band(X[w] + sext8(fetch()), 0xFFFF); wr(a, inc8(rd(a))); cyc = cyc + 23
  elseif op == 0x35 then
    local a = band(X[w] + sext8(fetch()), 0xFFFF); wr(a, dec8(rd(a))); cyc = cyc + 23
  elseif op == 0x36 then
    local a = band(X[w] + sext8(fetch()), 0xFFFF); wr(a, fetch()); cyc = cyc + 19
  elseif op >= 0x40 and op <= 0x7F and op ~= 0x76 and (band(op, 7) == 6 or band(rshift(op, 3), 7) == 6) then
    local a = band(X[w] + sext8(fetch()), 0xFFFF)
    if band(op, 7) == 6 then R[band(rshift(op, 3), 7)] = rd(a) else wr(a, R[band(op, 7)]) end
    cyc = cyc + 19
  elseif op >= 0x80 and op <= 0xBF and band(op, 7) == 6 then
    local a = band(X[w] + sext8(fetch()), 0xFFFF)
    alu(band(rshift(op, 3), 7), rd(a)); cyc = cyc + 19
  elseif op == 0xE1 then X[w] = pop(); cyc = cyc + 14
  elseif op == 0xE3 then
    local v = rd16(sp); wr16(sp, X[w]); X[w] = v; cyc = cyc + 23
  elseif op == 0xE5 then push(X[w]); cyc = cyc + 15
  elseif op == 0xE9 then pc = X[w]; cyc = cyc + 8
  elseif op == 0xF9 then sp = X[w]; cyc = cyc + 10
  elseif op == 0xCB then
    local a = band(X[w] + sext8(fetch()), 0xFFFF)
    local sub = fetch()
    local v = rd(a)
    local r = do_cb(sub, v)
    if rshift(sub, 6) ~= 1 then
      wr(a, r)
      local z = band(sub, 7)
      if z ~= 6 then R[z] = r end
      cyc = cyc + 23
    else cyc = cyc + 20 end
  else
    -- префикс не относится к инструкции: выполняем её как обычную (+4 такта за префикс)
    cyc = cyc + 4 + CYC[op]
    local x = rshift(op, 6)
    if x == 0 then exec_x0(op)
    elseif x == 1 then
      if op == 0x76 then halted = true
      else
        local yy, zz = band(rshift(op, 3), 7), band(op, 7)
        set8(yy, get8(zz))
      end
    elseif x == 2 then alu(band(rshift(op, 3), 7), get8(band(op, 7)))
    else
      if op == 0xED then exec_ed() else exec_x3(op) end
    end
  end
end

-- ===================== шаг =====================
local function step()
  local op = fetch()
  rr = rr + 1
  local x = rshift(op, 6)
  if x == 1 then
    cyc = cyc + CYC[op]
    if op == 0x76 then halted = true
    else set8(band(rshift(op, 3), 7), get8(band(op, 7))) end
  elseif x == 2 then
    cyc = cyc + CYC[op]
    alu(band(rshift(op, 3), 7), get8(band(op, 7)))
  elseif x == 0 then
    cyc = cyc + CYC[op]
    exec_x0(op)
  else
    if op == 0xDD then exec_index(0)
    elseif op == 0xFD then exec_index(1)
    elseif op == 0xED then exec_ed()
    else
      cyc = cyc + CYC[op]
      exec_x3(op)
    end
  end
end

-- ===================== публичный интерфейс =====================
local function cpu_reset()
  ffi.fill(R, 8, 0); ffi.fill(R2, 8, 0); ffi.fill(X, 4, 0)
  R[7] = 0xFF; f = 0xFF; R2[7] = 0xFF; f2 = 0xFF
  X[0], X[1] = 0xFFFF, 0xFFFF
  pc, sp, ri, rr = 0, 0xFFFF, 0, 0
  iff1, iff2, im, halted, ei_flag = false, false, 0, false, false
end

function z80.power_on()
  z80.busreq = false
  z80.reset_asserted = true
  z80.bank = 0
  z80.irq_line = false
  cpu_reset()
end

function z80.reset()
  z80.bank = 0
  cpu_reset()
end

-- Запись в 0xA06000: сдвиговый регистр, бит 0 входит со старшего конца, 9 записей
function z80.write_bank(v)
  z80.bank = bor(rshift(z80.bank, 1), lshift(band(v, 1), 8))
end

function z80.is_running()
  return not z80.busreq and not z80.reset_asserted
end

-- Для отладки/HUD
function z80.get_pc() return pc end
function z80.get_state() return pc, sp, R[7], f, R[0], R[1], R[2], R[3], R[4], R[5], iff1 end
-- Для тестов: прямой доступ к регистрам
z80._R, z80._X = R, X
function z80._set(npc, nsp) pc = npc; if nsp then sp = nsp end end
function z80._flags() return f end

-- Исполнить >= budget тактов Z80, вернуть реально потраченные
function z80.run(budget)
  cyc = 0
  while cyc < budget do
    local blocked = ei_flag
    ei_flag = false
    if z80.irq_line and iff1 and not blocked then
      halted = false
      iff1 = false; iff2 = false
      if im == 2 then
        push(pc)
        pc = rd16(ri * 256 + 0xFF)
        cyc = cyc + 19
      else
        push(pc)
        pc = 0x38
        cyc = cyc + 13
      end
    elseif halted then
      cyc = budget                                   -- HALT: ждём прерывания, сразу тратим весь бюджет
    else
      step()
    end
  end
  return cyc
end

return z80
