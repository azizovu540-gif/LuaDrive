-- m68k.lua: Motorola 68000 (Этап 3)
--
-- Устройство ядра:
--   * регистры D0-D7/A0-A7 лежат в ffi-структуре; PC, флаги X N Z V C и старший байт SR — Lua-upvalue'ы
--     (JIT держит их в регистрах, а структура синхронизируется в конце m68k.run);
--   * таблица диспетчеризации ops[0..65535] заполняется один раз при загрузке (classify);
--     обработчики группируются по инструкциям и сами достают поля из опкода;
--   * Effective Address: ea_calc (адрес + побочные эффекты (An)+/-(An)), ea_load/ea_store (чтение-модификация-запись
--     без повторного вычисления адреса), ea_write (запись в независимо декодированный приёмник, нужен MOVE);
--   * значения 32 бит везде беззнаковые Lua-числа (0..4294967295); знаковые получаются через sextN;
--   * в run() и обработчиках нет аллокаций (все таблицы и замыкания создаются на этапе загрузки).
--
-- Упрощения: нет Address Error / Bus Error на невыровненном доступе (шина маскирует адрес);
-- тайминги приблизительные (по таблицам режимов EA), не побитно точные.
local ffi = require("ffi")
local bit = require("bit")
local bus = require("bus")

local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
local lshift, rshift, arshift, rol = bit.lshift, bit.rshift, bit.arshift, bit.rol
local floor = math.floor

local read8, read16, read32 = bus.read8, bus.read16, bus.read32
local write8, write16, write32 = bus.write8, bus.write16, bus.write32

ffi.cdef[[
typedef struct {
  uint32_t d[8];
  uint32_t a[8];      /* a[7] = активный стек (USP или SSP по биту S в SR) */
  uint32_t pc;        /* копия для HUD/отладки (обновляется в конце run) */
  uint16_t sr;
  uint8_t  irq;
  uint8_t  stopped;
} md_m68k_t;
]]

local m68k = {}
local cpu = ffi.new("md_m68k_t")
local D, A = cpu.d, cpu.a
m68k.cpu = cpu
m68k.total_cycles = 0
m68k.is_stub = false
m68k.irq_ack = nil            -- callback(level): main ставит vdp.irq_ack
m68k.illegal_count = 0
m68k.last_illegal = 0
m68k.last_op = 0

-- ===================== состояние =====================
local pc = 0
local srh = 0x2700                         -- T . S . . I2 I1 I0 (биты 15,13,10-8)
local X, N, Z, V, C = 0, 0, 0, 0, 0
local other_sp = 0                         -- неактивный стек (USP, когда S=1; SSP, когда S=0)
local stopped = false
local irq = 0
local cyc = 0

-- ===================== утилиты =====================
local MSK  = { [0] = 0xFF, 0xFFFF, 0xFFFFFFFF }
local SIGN = { [0] = 0x80, 0x8000, 0x80000000 }
local BITS = { [0] = 8, 16, 32 }

local function u32(x) if x < 0 then return x + 4294967296 end return x end
local function wrap(s, x)
  if s == 2 then return x % 4294967296 end
  return band(x, MSK[s])
end
local function sext8(x)  if x >= 0x80 then return x - 0x100 end return x end
local function sext16(x) if x >= 0x8000 then return x - 0x10000 end return x end
local function sext32(x) if x >= 0x80000000 then return x - 4294967296 end return x end
local function sext(s, x)
  if s == 0 then return sext8(x) elseif s == 1 then return sext16(x) end
  return sext32(x)
end

local function get_sr() return srh + X * 16 + N * 8 + Z * 4 + V * 2 + C end

local function set_sr(v)
  v = band(v, 0xFFFF)
  if band(v, 0x2000) ~= band(srh, 0x2000) then      -- смена режима user/supervisor → меняем стек
    local t = A[7]; A[7] = other_sp; other_sp = t
  end
  srh = band(v, 0xA700)
  X = band(rshift(v, 4), 1); N = band(rshift(v, 3), 1); Z = band(rshift(v, 2), 1)
  V = band(rshift(v, 1), 1); C = band(v, 1)
end

local function is_super() return band(srh, 0x2000) ~= 0 end

local function fetch16() local v = read16(pc); pc = pc + 2; return v end
local function fetch32() local v = read32(pc); pc = pc + 4; return v end

local function mread(s, a)
  if s == 0 then return read8(a) elseif s == 1 then return read16(a) end
  return read32(a)
end
local function mwrite(s, a, v)
  if s == 0 then write8(a, v) elseif s == 1 then write16(a, v) else write32(a, v) end
end

local function push16(v) local sp = (A[7] - 2) % 4294967296; A[7] = sp; write16(sp, v) end
local function push32(v) local sp = (A[7] - 4) % 4294967296; A[7] = sp; write32(sp, v) end
local function pop16() local sp = A[7]; A[7] = (sp + 2) % 4294967296; return read16(sp) end
local function pop32() local sp = A[7]; A[7] = (sp + 4) % 4294967296; return read32(sp) end

-- ===================== исключения и прерывания =====================
local function exception(vec, stacked_pc)
  local old = get_sr()
  set_sr(bor(band(old, 0x7FFF), 0x2000))           -- supervisor, trace off
  push32(stacked_pc)
  push16(old)
  pc = band(read32(vec * 4), 0xFFFFFF)
  stopped = false
  cyc = cyc + 34
end

local function service_irq(level)
  stopped = false
  local old = get_sr()
  set_sr(bor(band(old, 0x7FFF), 0x2000))
  srh = bor(band(srh, 0xF8FF), lshift(level, 8))   -- маска прерываний = уровень
  push32(pc)
  push16(old)
  pc = band(read32((24 + level) * 4), 0xFFFFFF)    -- autovector
  cyc = cyc + 44
  local ack = m68k.irq_ack
  if ack then ack(level) end
end

-- ===================== Effective Address =====================
local EACW = { [0] = 0, 0, 4, 4, 6, 8, 10, 8, 12, 8, 10, 4, 4, 4, 4 }
local EACL = { [0] = 0, 0, 8, 8, 10, 12, 14, 12, 16, 12, 14, 8, 8, 8, 8 }
local LEAC = { [0] = 0, 0, 4, 0, 0, 8, 12, 8, 12, 8, 12, 0, 0, 0, 0 }
local JMPC = { [0] = 0, 0, 8, 0, 0, 10, 14, 10, 12, 10, 14, 0, 0, 0, 0 }

local function eidx(mode, reg) if mode < 7 then return mode end return 7 + reg end
local function eac(s, mode, reg)
  local i = (mode < 7) and mode or (7 + reg)
  if s == 2 then return EACL[i] end
  return EACW[i]
end

local function index_addr(base)
  local ext = fetch16()
  local xn = band(rshift(ext, 12), 7)
  local x
  if band(ext, 0x8000) ~= 0 then x = A[xn] else x = D[xn] end
  if band(ext, 0x0800) == 0 then x = sext16(band(x, 0xFFFF)) end
  return base + x + sext8(band(ext, 0xFF))
end

-- Адрес операнда для режимов 2..7 (с побочными эффектами (An)+ / -(An) и чтением слов расширения)
local function ea_calc(mode, reg, s)
  if mode == 2 then
    return A[reg]
  elseif mode == 3 then
    local a = A[reg]
    local inc
    if s == 0 then inc = (reg == 7) and 2 or 1 elseif s == 1 then inc = 2 else inc = 4 end
    A[reg] = (a + inc) % 4294967296
    return a
  elseif mode == 4 then
    local dec
    if s == 0 then dec = (reg == 7) and 2 or 1 elseif s == 1 then dec = 2 else dec = 4 end
    local a = (A[reg] - dec) % 4294967296
    A[reg] = a
    return a
  elseif mode == 5 then
    local base = A[reg]
    return base + sext16(fetch16())
  elseif mode == 6 then
    return index_addr(A[reg])
  else
    if reg == 0 then return sext16(fetch16())
    elseif reg == 1 then return fetch32()
    elseif reg == 2 then
      local base = pc
      return base + sext16(fetch16())
    elseif reg == 3 then
      return index_addr(pc)
    else                                   -- #immediate
      local a
      if s == 0 then a = pc + 1; pc = pc + 2
      elseif s == 1 then a = pc; pc = pc + 2
      else a = pc; pc = pc + 4 end
      return a
    end
  end
end

local cur_mode, cur_reg, cur_addr = 0, 0, 0

local function setd(reg, s, v)
  if s == 2 then D[reg] = v
  elseif s == 1 then D[reg] = bor(band(D[reg], 0xFFFF0000), v)
  else D[reg] = bor(band(D[reg], 0xFFFFFF00), v) end
end

-- Прочитать операнд и запомнить, куда его потом записывать (ea_store)
local function ea_load(mode, reg, s)
  cur_mode = mode; cur_reg = reg
  if mode == 0 then
    local v = D[reg]
    if s == 2 then return v end
    return band(v, MSK[s])
  elseif mode == 1 then
    local v = A[reg]
    if s == 2 then return v end
    return band(v, MSK[s])
  end
  cur_addr = ea_calc(mode, reg, s)
  return mread(s, cur_addr)
end

local function ea_store(s, v)
  if cur_mode == 0 then setd(cur_reg, s, v)
  elseif cur_mode == 1 then
    if s == 1 then A[cur_reg] = sext16(v) % 4294967296 else A[cur_reg] = v end
  else mwrite(s, cur_addr, v) end
end

-- Записать в независимо декодируемый приёмник (MOVE)
local function ea_write(mode, reg, s, v)
  if mode == 0 then setd(reg, s, v)
  elseif mode == 1 then
    if s == 1 then A[reg] = sext16(v) % 4294967296 else A[reg] = v end
  else mwrite(s, ea_calc(mode, reg, s), v) end
end

-- ===================== флаги и АЛУ =====================
local function set_nz(s, r)
  if band(r, SIGN[s]) ~= 0 then N = 1 else N = 0 end
  if r == 0 then Z = 1 else Z = 0 end
end

-- Во всех f_*: (размер, источник, приёмник) → результат; приёмник op= источник
local function f_add(s, src, dst)
  local t = src + dst
  local r = wrap(s, t)
  local sm = SIGN[s]
  local ds = band(dst, sm)
  if t > MSK[s] then C = 1 else C = 0 end
  X = C
  if band(src, sm) == ds and band(r, sm) ~= ds then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r == 0 then Z = 1 else Z = 0 end
  return r
end

local function f_sub(s, src, dst)
  local r = wrap(s, dst - src)
  local sm = SIGN[s]
  local ds = band(dst, sm)
  if src > dst then C = 1 else C = 0 end
  X = C
  if band(src, sm) ~= ds and band(r, sm) ~= ds then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r == 0 then Z = 1 else Z = 0 end
  return r
end

local function f_cmp(s, src, dst)
  local r = wrap(s, dst - src)
  local sm = SIGN[s]
  local ds = band(dst, sm)
  if src > dst then C = 1 else C = 0 end
  if band(src, sm) ~= ds and band(r, sm) ~= ds then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r == 0 then Z = 1 else Z = 0 end
  return r
end

local function f_addx(s, src, dst)
  local t = src + dst + X
  local r = wrap(s, t)
  local sm = SIGN[s]
  local ds = band(dst, sm)
  if t > MSK[s] then C = 1 else C = 0 end
  X = C
  if band(src, sm) == ds and band(r, sm) ~= ds then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r ~= 0 then Z = 0 end
  return r
end

local function f_subx(s, src, dst)
  local r = wrap(s, dst - src - X)
  local sm = SIGN[s]
  local ds = band(dst, sm)
  if src + X > dst then C = 1 else C = 0 end
  X = C
  if band(src, sm) ~= ds and band(r, sm) ~= ds then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r ~= 0 then Z = 0 end
  return r
end

local function f_negx(s, v)
  local r = wrap(s, 0 - v - X)
  local sm = SIGN[s]
  if v + X > 0 then C = 1 else C = 0 end
  X = C
  if band(band(v, r), sm) ~= 0 then V = 1 else V = 0 end
  if band(r, sm) ~= 0 then N = 1 else N = 0 end
  if r ~= 0 then Z = 0 end
  return r
end

local function f_and(s, src, dst)
  local r = u32(band(src, dst))
  set_nz(s, r); V = 0; C = 0
  return r
end
local function f_or(s, src, dst)
  local r = u32(bor(src, dst))
  set_nz(s, r); V = 0; C = 0
  return r
end
local function f_eor(s, src, dst)
  local r = u32(bxor(src, dst))
  set_nz(s, r); V = 0; C = 0
  return r
end

-- BCD (алгоритмы по Musashi)
local function bcd_add(dst, src)
  local res = band(src, 0xF) + band(dst, 0xF) + X
  if res > 9 then res = res + 6 end
  res = res + band(src, 0xF0) + band(dst, 0xF0)
  if res > 0x99 then C = 1; res = res - 0xA0 else C = 0 end
  X = C
  res = band(res, 0xFF)
  if res ~= 0 then Z = 0 end
  return res
end

local function bcd_sub(dst, src)
  local res = band(dst, 0xF) - band(src, 0xF) - X
  if res < 0 or res > 9 then res = res - 6 end
  res = res + band(dst, 0xF0) - band(src, 0xF0)
  if res > 0x99 or res < 0 then C = 1; res = res + 0xA0 else C = 0 end
  X = C
  res = band(res, 0xFF)
  if res ~= 0 then Z = 0 end
  return res
end

-- Сдвиги/ротации. kind: 0 AS, 1 LS, 2 ROX, 3 RO
local function do_shift(kind, left, s, val, cnt)
  local bits = BITS[s]
  local sm = SIGN[s]
  local r = val
  V = 0
  if cnt == 0 then
    if kind == 2 then C = X else C = 0 end
  elseif kind <= 1 then
    if left then
      if cnt > bits then
        r = 0; C = 0
      else
        C = band(rshift(val, bits - cnt), 1)
        if cnt == bits then r = 0 else r = wrap(s, lshift(val, cnt)) end
      end
      if kind == 0 then                              -- ASL: V=1, если знаковый бит менялся
        local n = cnt + 1
        if n > bits then n = bits end
        local top = rshift(val, bits - n) % 4294967296
        local allones = 2 ^ n - 1
        if top ~= 0 and top ~= allones then V = 1 end
      end
    elseif kind == 1 then                            -- LSR
      if cnt > bits then
        r = 0; C = 0
      else
        C = band(rshift(val, cnt - 1), 1)
        if cnt == bits then r = 0 else r = rshift(val, cnt) end
      end
    else                                             -- ASR
      local sv = sext(s, val)
      if cnt >= bits then
        if sv < 0 then r = MSK[s]; C = 1 else r = 0; C = 0 end
      else
        C = band(arshift(sv, cnt - 1), 1)
        r = wrap(s, arshift(sv, cnt))
      end
    end
    X = C
  elseif kind == 3 then                              -- ROL / ROR
    local c = cnt % bits
    if left then
      if c ~= 0 then r = wrap(s, bor(lshift(val, c), rshift(val, bits - c))) end
      C = band(r, 1)
    else
      if c ~= 0 then r = wrap(s, bor(rshift(val, c), lshift(val, bits - c))) end
      if band(r, sm) ~= 0 then C = 1 else C = 0 end
    end
  else                                               -- ROXL / ROXR (через X)
    local c = cnt % (bits + 1)
    local x = X
    if left then
      for _ = 1, c do
        local nx = (band(r, sm) ~= 0) and 1 or 0
        r = wrap(s, lshift(r, 1) + x)
        x = nx
      end
    else
      for _ = 1, c do
        local nx = band(r, 1)
        r = rshift(r, 1)
        if x ~= 0 then r = r + sm end
        x = nx
      end
    end
    X = x; C = x
  end
  set_nz(s, r)
  return r
end

local function test_cond(c)
  if c == 0 then return true
  elseif c == 1 then return false
  elseif c == 2 then return C == 0 and Z == 0
  elseif c == 3 then return C == 1 or Z == 1
  elseif c == 4 then return C == 0
  elseif c == 5 then return C == 1
  elseif c == 6 then return Z == 0
  elseif c == 7 then return Z == 1
  elseif c == 8 then return V == 0
  elseif c == 9 then return V == 1
  elseif c == 10 then return N == 0
  elseif c == 11 then return N == 1
  elseif c == 12 then return N == V
  elseif c == 13 then return N ~= V
  elseif c == 14 then return Z == 0 and N == V
  end
  return Z == 1 or N ~= V
end

-- ===================== обработчики инструкций =====================
-- Обработчики лежат в таблице H: у LuaJIT лимит 200 локальных переменных и 60 upvalue на функцию.
local H = {}
function H.illegal(op)
  m68k.illegal_count = m68k.illegal_count + 1
  m68k.last_illegal = pc - 2
  m68k.last_op = op
  exception(4, pc - 2)
end
function H.line_a(op) m68k.illegal_count = m68k.illegal_count + 1; m68k.last_illegal = pc - 2; m68k.last_op = op; exception(10, pc - 2) end
function H.line_f(op) m68k.illegal_count = m68k.illegal_count + 1; m68k.last_illegal = pc - 2; m68k.last_op = op; exception(11, pc - 2) end
function H.priv_violation() exception(8, pc - 2) end

-- ---- MOVE / MOVEA ----
function H.op_move(op)
  local g = rshift(op, 12)
  local s
  if g == 1 then s = 0 elseif g == 3 then s = 1 else s = 2 end
  local sm, sr = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(sm, sr, s)
  local dm, dr = band(rshift(op, 6), 7), band(rshift(op, 9), 7)
  if dm == 1 then
    if s == 1 then A[dr] = sext16(v) % 4294967296 else A[dr] = v end
  else
    ea_write(dm, dr, s, v)
    set_nz(s, v); V = 0; C = 0
  end
  cyc = cyc + 4 + eac(s, sm, sr) + eac(s, dm, dr)
end

-- ---- группа 0: непосредственные, битовые, MOVEP ----
local function make_imm(fn, store)
  return function(op)
    local s = band(rshift(op, 6), 3)
    local imm
    if s == 2 then imm = fetch32() else imm = band(fetch16(), MSK[s]) end
    local mode, reg = band(rshift(op, 3), 7), band(op, 7)
    local dst = ea_load(mode, reg, s)
    local r = fn(s, imm, dst)
    if store then ea_store(s, r) end
    cyc = cyc + ((s == 2) and 16 or 8) + eac(s, mode, reg)
  end
end
H.h_ori, H.h_andi, H.h_eori = make_imm(f_or, true), make_imm(f_and, true), make_imm(f_eor, true)
H.h_subi, H.h_addi, H.h_cmpi = make_imm(f_sub, true), make_imm(f_add, true), make_imm(f_cmp, false)

local function make_ccr(f, tosr)
  return function(op)
    local imm = fetch16()
    if tosr then
      if not is_super() then exception(8, pc - 4); return end
      set_sr(f(get_sr(), imm))
    else
      local sr = get_sr()
      set_sr(bor(band(sr, 0xFF00), band(f(band(sr, 0xFF), band(imm, 0xFF)), 0x1F)))
    end
    cyc = cyc + 20
  end
end

local function make_bit(kind, dynamic)    -- 0 BTST, 1 BCHG, 2 BCLR, 3 BSET
  return function(op)
    local bitnum
    if dynamic then bitnum = D[band(rshift(op, 9), 7)] else bitnum = band(fetch16(), 0xFF) end
    local mode, reg = band(rshift(op, 3), 7), band(op, 7)
    if mode == 0 then
      local v = D[reg]
      local m = lshift(1, band(bitnum, 31))
      if band(v, m) == 0 then Z = 1 else Z = 0 end
      if kind == 1 then D[reg] = bxor(v, m)
      elseif kind == 2 then D[reg] = band(v, bnot(m))
      elseif kind == 3 then D[reg] = bor(v, m) end
      if kind == 0 then cyc = cyc + 6 elseif kind == 2 then cyc = cyc + 10 else cyc = cyc + 8 end
    else
      local v = ea_load(mode, reg, 0)
      local m = lshift(1, band(bitnum, 7))
      if band(v, m) == 0 then Z = 1 else Z = 0 end
      if kind ~= 0 then
        local r
        if kind == 1 then r = bxor(v, m) elseif kind == 2 then r = band(v, bnot(m)) else r = bor(v, m) end
        ea_store(0, band(r, 0xFF))
      end
      cyc = cyc + 8 + eac(0, mode, reg)
    end
  end
end

function H.op_movep(op)
  local dn, an, opm = band(rshift(op, 9), 7), band(op, 7), band(rshift(op, 6), 7)
  local addr = A[an] + sext16(fetch16())
  if opm == 4 then
    D[dn] = bor(band(D[dn], 0xFFFF0000), bor(lshift(read8(addr), 8), read8(addr + 2)))
  elseif opm == 5 then
    D[dn] = u32(bor(bor(lshift(read8(addr), 24), lshift(read8(addr + 2), 16)),
                    bor(lshift(read8(addr + 4), 8), read8(addr + 6))))
  elseif opm == 6 then
    local v = D[dn]
    write8(addr, band(rshift(v, 8), 0xFF)); write8(addr + 2, band(v, 0xFF))
  else
    local v = D[dn]
    write8(addr, band(rshift(v, 24), 0xFF)); write8(addr + 2, band(rshift(v, 16), 0xFF))
    write8(addr + 4, band(rshift(v, 8), 0xFF)); write8(addr + 6, band(v, 0xFF))
  end
  if opm == 4 or opm == 6 then cyc = cyc + 16 else cyc = cyc + 24 end
end

-- ---- группа 4: прочее ----
function H.op_lea(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  A[band(rshift(op, 9), 7)] = ea_calc(mode, reg, 2) % 4294967296
  cyc = cyc + 4 + LEAC[eidx(mode, reg)]
end

function H.op_pea(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  push32(ea_calc(mode, reg, 2) % 4294967296)
  cyc = cyc + 8 + LEAC[eidx(mode, reg)]
end

function H.op_jmp(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  pc = band(ea_calc(mode, reg, 2), 0xFFFFFF)
  cyc = cyc + JMPC[eidx(mode, reg)]
end

function H.op_jsr(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local a = ea_calc(mode, reg, 2)
  push32(pc)
  pc = band(a, 0xFFFFFF)
  cyc = cyc + 8 + JMPC[eidx(mode, reg)]
end

function H.op_movem(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local s = (band(op, 0x40) ~= 0) and 2 or 1
  local mask = fetch16()
  local sz = (s == 2) and 4 or 2
  local n = 0
  if band(op, 0x400) ~= 0 then                       -- память → регистры
    local addr
    if mode == 3 then addr = A[reg] else addr = ea_calc(mode, reg, s) end
    for i = 0, 15 do
      if band(mask, lshift(1, i)) ~= 0 then
        local v
        if s == 1 then v = sext16(read16(addr)) % 4294967296 else v = read32(addr) end
        if i < 8 then D[i] = v else A[i - 8] = v end
        addr = addr + sz
        n = n + 1
      end
    end
    if mode == 3 then A[reg] = addr % 4294967296 end
    cyc = cyc + 12 + n * sz * 2 + eac(s, mode, reg)
  else                                               -- регистры → память
    if mode == 4 then
      local addr = A[reg]
      for i = 0, 15 do
        if band(mask, lshift(1, i)) ~= 0 then
          local r = 15 - i                           -- в маске predecrement бит 0 = A7 ... бит 15 = D0
          local v
          if r < 8 then v = D[r] else v = A[r - 8] end
          addr = addr - sz
          if s == 2 then write32(addr, v) else write16(addr, v) end
          n = n + 1
        end
      end
      A[reg] = addr % 4294967296
    else
      local addr = ea_calc(mode, reg, s)
      for i = 0, 15 do
        if band(mask, lshift(1, i)) ~= 0 then
          local v
          if i < 8 then v = D[i] else v = A[i - 8] end
          if s == 2 then write32(addr, v) else write16(addr, v) end
          addr = addr + sz
          n = n + 1
        end
      end
    end
    cyc = cyc + 8 + n * sz * 2 + eac(s, mode, reg)
  end
end

function H.op_chk(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local bound = sext16(ea_load(mode, reg, 1))
  local v = sext16(band(D[band(rshift(op, 9), 7)], 0xFFFF))
  cyc = cyc + 10 + eac(1, mode, reg)
  if v < 0 then N = 1; exception(6, pc)
  elseif v > bound then N = 0; exception(6, pc) end
end

function H.op_ext_w(op)
  local reg = band(op, 7)
  local r = band(sext8(band(D[reg], 0xFF)), 0xFFFF)
  setd(reg, 1, r)
  set_nz(1, r); V = 0; C = 0
  cyc = cyc + 4
end
function H.op_ext_l(op)
  local reg = band(op, 7)
  local r = sext16(band(D[reg], 0xFFFF)) % 4294967296
  D[reg] = r
  set_nz(2, r); V = 0; C = 0
  cyc = cyc + 4
end
function H.op_swap(op)
  local reg = band(op, 7)
  local r = u32(rol(D[reg], 16))
  D[reg] = r
  set_nz(2, r); V = 0; C = 0
  cyc = cyc + 4
end

local function mcyc(s, mode, reg)
  if mode == 0 then return (s == 2) and 6 or 4 end
  return ((s == 2) and 12 or 8) + eac(s, mode, reg)
end

function H.op_clr(op)
  local s = band(rshift(op, 6), 3)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  ea_load(mode, reg, s)
  ea_store(s, 0)
  N = 0; Z = 1; V = 0; C = 0
  cyc = cyc + mcyc(s, mode, reg)
end
function H.op_neg(op)
  local s = band(rshift(op, 6), 3)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, s)
  ea_store(s, f_sub(s, v, 0))
  cyc = cyc + mcyc(s, mode, reg)
end
function H.op_negx(op)
  local s = band(rshift(op, 6), 3)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, s)
  ea_store(s, f_negx(s, v))
  cyc = cyc + mcyc(s, mode, reg)
end
function H.op_not(op)
  local s = band(rshift(op, 6), 3)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, s)
  local r = wrap(s, bnot(v))
  ea_store(s, r)
  set_nz(s, r); V = 0; C = 0
  cyc = cyc + mcyc(s, mode, reg)
end
function H.op_tst(op)
  local s = band(rshift(op, 6), 3)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, s)
  set_nz(s, v); V = 0; C = 0
  cyc = cyc + 4 + eac(s, mode, reg)
end
function H.op_tas(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, 0)
  set_nz(0, v); V = 0; C = 0
  ea_store(0, bor(v, 0x80))
  cyc = cyc + ((mode == 0) and 4 or (10 + eac(0, mode, reg)))
end
function H.op_nbcd(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, 0)
  ea_store(0, bcd_sub(0, v))
  cyc = cyc + ((mode == 0) and 6 or (8 + eac(0, mode, reg)))
end

function H.op_move_from_sr(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  ea_write(mode, reg, 1, get_sr())
  cyc = cyc + ((mode == 0) and 6 or (8 + eac(1, mode, reg)))
end
function H.op_move_to_ccr(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, 1)
  set_sr(bor(band(get_sr(), 0xFF00), band(v, 0x1F)))
  cyc = cyc + 12 + eac(1, mode, reg)
end
function H.op_move_to_sr(op)
  if not is_super() then H.priv_violation(); return end
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  set_sr(ea_load(mode, reg, 1))
  cyc = cyc + 12 + eac(1, mode, reg)
end

function H.op_trap(op) cyc = cyc + 0; exception(32 + band(op, 15), pc) end
function H.op_trapv(op) if V ~= 0 then exception(7, pc) end; cyc = cyc + 4 end
function H.op_link(op)
  local reg = band(op, 7)
  local disp = sext16(fetch16())
  push32(A[reg])
  A[reg] = A[7]
  A[7] = (A[7] + disp) % 4294967296
  cyc = cyc + 16
end
function H.op_unlk(op)
  local reg = band(op, 7)
  A[7] = A[reg]
  A[reg] = pop32()
  cyc = cyc + 12
end
function H.op_move_to_usp(op)
  if not is_super() then H.priv_violation(); return end
  other_sp = A[band(op, 7)]
  cyc = cyc + 4
end
function H.op_move_from_usp(op)
  if not is_super() then H.priv_violation(); return end
  A[band(op, 7)] = other_sp
  cyc = cyc + 4
end
function H.op_reset(op) if not is_super() then H.priv_violation(); return end; cyc = cyc + 132 end
function H.op_nop(op) cyc = cyc + 4 end
function H.op_stop(op)
  if not is_super() then H.priv_violation(); return end
  set_sr(fetch16())
  stopped = true
  cyc = cyc + 4
end
function H.op_rte(op)
  if not is_super() then H.priv_violation(); return end
  local sr = pop16()
  local npc = pop32()
  set_sr(sr)
  pc = band(npc, 0xFFFFFF)
  cyc = cyc + 20
end
function H.op_rts(op) pc = band(pop32(), 0xFFFFFF); cyc = cyc + 16 end
function H.op_rtr(op)
  local ccr = pop16()
  pc = band(pop32(), 0xFFFFFF)
  set_sr(bor(band(get_sr(), 0xFF00), band(ccr, 0x1F)))
  cyc = cyc + 20
end

-- ---- группа 5: ADDQ/SUBQ/Scc/DBcc ----
local function make_q(is_add)
  return function(op)
    local data = band(rshift(op, 9), 7)
    if data == 0 then data = 8 end
    local s = band(rshift(op, 6), 3)
    local mode, reg = band(rshift(op, 3), 7), band(op, 7)
    if mode == 1 then
      if is_add then A[reg] = (A[reg] + data) % 4294967296 else A[reg] = (A[reg] - data) % 4294967296 end
      cyc = cyc + 8
    else
      local v = ea_load(mode, reg, s)
      local r
      if is_add then r = f_add(s, data, v) else r = f_sub(s, data, v) end
      ea_store(s, r)
      cyc = cyc + mcyc(s, mode, reg)
    end
  end
end

function H.op_scc(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local t = test_cond(band(rshift(op, 8), 15))
  local v = t and 0xFF or 0
  if mode == 0 then
    setd(reg, 0, v)
    cyc = cyc + (t and 6 or 4)
  else
    ea_write(mode, reg, 0, v)
    cyc = cyc + 8 + eac(0, mode, reg)
  end
end

function H.op_dbcc(op)
  local reg = band(op, 7)
  local base = pc
  if test_cond(band(rshift(op, 8), 15)) then
    pc = pc + 2
    cyc = cyc + 12
  else
    local cnt = band(D[reg], 0xFFFF) - 1
    if cnt < 0 then cnt = 0xFFFF end
    D[reg] = bor(band(D[reg], 0xFFFF0000), cnt)
    if cnt ~= 0xFFFF then
      pc = band(base + sext16(read16(base)), 0xFFFFFF)
      cyc = cyc + 10
    else
      pc = pc + 2
      cyc = cyc + 14
    end
  end
end

-- ---- группа 6: Bcc / BRA / BSR ----
function H.op_bcc(op)
  local disp = band(op, 0xFF)
  local base = pc
  if test_cond(band(rshift(op, 8), 15)) then
    if disp == 0 then pc = band(base + sext16(read16(base)), 0xFFFFFF)
    else pc = band(base + sext8(disp), 0xFFFFFF) end
    cyc = cyc + 10
  else
    if disp == 0 then pc = pc + 2; cyc = cyc + 12 else cyc = cyc + 8 end
  end
end

function H.op_bsr(op)
  local disp = band(op, 0xFF)
  local base = pc
  if disp == 0 then
    push32(pc + 2)
    pc = band(base + sext16(read16(base)), 0xFFFFFF)
  else
    push32(pc)
    pc = band(base + sext8(disp), 0xFFFFFF)
  end
  cyc = cyc + 18
end

-- ---- группа 7: MOVEQ ----
function H.op_moveq(op)
  local r = sext8(band(op, 0xFF)) % 4294967296
  D[band(rshift(op, 9), 7)] = r
  set_nz(2, r); V = 0; C = 0
  cyc = cyc + 4
end

-- ---- группы 8/9/B/C/D: двухоперандные ----
local function make_alu(fn, store)
  return function(op)
    local opm = band(rshift(op, 6), 7)
    local mode, reg = band(rshift(op, 3), 7), band(op, 7)
    local dn = band(rshift(op, 9), 7)
    if opm < 3 then
      local s = opm
      local src = ea_load(mode, reg, s)
      local dv = D[dn]
      if s < 2 then dv = band(dv, MSK[s]) end
      local r = fn(s, src, dv)
      if store then setd(dn, s, r) end
      cyc = cyc + ((s == 2) and 6 or 4) + eac(s, mode, reg)
    else
      local s = opm - 4
      local dst = ea_load(mode, reg, s)
      local sv = D[dn]
      if s < 2 then sv = band(sv, MSK[s]) end
      ea_store(s, fn(s, sv, dst))
      cyc = cyc + ((s == 2) and 12 or 8) + eac(s, mode, reg)
    end
  end
end

function H.op_adda(op)
  local an = band(rshift(op, 9), 7)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local s = (band(rshift(op, 6), 7) == 3) and 1 or 2
  local src = ea_load(mode, reg, s)
  if s == 1 then src = sext16(src) end
  A[an] = (A[an] + src) % 4294967296
  cyc = cyc + ((s == 1) and 8 or 6) + eac(s, mode, reg)
end
function H.op_suba(op)
  local an = band(rshift(op, 9), 7)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local s = (band(rshift(op, 6), 7) == 3) and 1 or 2
  local src = ea_load(mode, reg, s)
  if s == 1 then src = sext16(src) end
  A[an] = (A[an] - src) % 4294967296
  cyc = cyc + ((s == 1) and 8 or 6) + eac(s, mode, reg)
end
function H.op_cmpa(op)
  local an = band(rshift(op, 9), 7)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local s = (band(rshift(op, 6), 7) == 3) and 1 or 2
  local src = ea_load(mode, reg, s)
  if s == 1 then src = sext16(src) % 4294967296 end
  f_cmp(2, src, A[an])
  cyc = cyc + 6 + eac(s, mode, reg)
end

function H.op_cmpm(op)
  local s = band(rshift(op, 6), 3)
  local ax, ay = band(rshift(op, 9), 7), band(op, 7)
  local src = mread(s, ea_calc(3, ay, s))
  local dst = mread(s, ea_calc(3, ax, s))
  f_cmp(s, src, dst)
  cyc = cyc + ((s == 2) and 20 or 12)
end

local function make_x(fn)
  return function(op)
    local s = band(rshift(op, 6), 3)
    local rx, ry = band(rshift(op, 9), 7), band(op, 7)
    if band(op, 8) ~= 0 then
      local src = mread(s, ea_calc(4, ry, s))
      local da = ea_calc(4, rx, s)
      local dst = mread(s, da)
      mwrite(s, da, fn(s, src, dst))
      cyc = cyc + ((s == 2) and 30 or 18)
    else
      local src, dst = D[ry], D[rx]
      if s < 2 then src = band(src, MSK[s]); dst = band(dst, MSK[s]) end
      setd(rx, s, fn(s, src, dst))
      cyc = cyc + ((s == 2) and 8 or 4)
    end
  end
end

local function make_bcd(fn)
  return function(op)
    local rx, ry = band(rshift(op, 9), 7), band(op, 7)
    if band(op, 8) ~= 0 then
      local src = read8(ea_calc(4, ry, 0))
      local da = ea_calc(4, rx, 0)
      write8(da, fn(read8(da), src))
      cyc = cyc + 18
    else
      setd(rx, 0, fn(band(D[rx], 0xFF), band(D[ry], 0xFF)))
      cyc = cyc + 6
    end
  end
end

function H.op_exg(op)
  local rx, ry = band(rshift(op, 9), 7), band(op, 7)
  local opm = band(op, 0xF8)
  local t
  if opm == 0x40 then t = D[rx]; D[rx] = D[ry]; D[ry] = t
  elseif opm == 0x48 then t = A[rx]; A[rx] = A[ry]; A[ry] = t
  else t = D[rx]; D[rx] = A[ry]; A[ry] = t end
  cyc = cyc + 6
end

function H.op_mulu(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local dn = band(rshift(op, 9), 7)
  local r = band(D[dn], 0xFFFF) * ea_load(mode, reg, 1)
  D[dn] = r
  set_nz(2, r); V = 0; C = 0
  cyc = cyc + 70 + eac(1, mode, reg)
end
function H.op_muls(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local dn = band(rshift(op, 9), 7)
  local r = (sext16(band(D[dn], 0xFFFF)) * sext16(ea_load(mode, reg, 1))) % 4294967296
  D[dn] = r
  set_nz(2, r); V = 0; C = 0
  cyc = cyc + 70 + eac(1, mode, reg)
end
function H.op_divu(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local dn = band(rshift(op, 9), 7)
  local src = ea_load(mode, reg, 1)
  if src == 0 then exception(5, pc); return end
  local dst = D[dn]
  local q = floor(dst / src)
  if q > 0xFFFF then
    V = 1; C = 0; N = 1; Z = 0
  else
    D[dn] = bor(lshift(dst - q * src, 16), q)
    if band(q, 0x8000) ~= 0 then N = 1 else N = 0 end
    if q == 0 then Z = 1 else Z = 0 end
    V = 0; C = 0
  end
  cyc = cyc + 140 + eac(1, mode, reg)
end
function H.op_divs(op)
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local dn = band(rshift(op, 9), 7)
  local src = sext16(ea_load(mode, reg, 1))
  if src == 0 then exception(5, pc); return end
  local dst = sext32(D[dn])
  local q = dst / src
  if q >= 0 then q = floor(q) else q = -floor(-q) end
  if q > 32767 or q < -32768 then
    V = 1; C = 0; N = 1; Z = 0
  else
    local rem = dst - q * src
    D[dn] = bor(lshift(band(rem, 0xFFFF), 16), band(q, 0xFFFF))
    if q < 0 then N = 1 else N = 0 end
    if q == 0 then Z = 1 else Z = 0 end
    V = 0; C = 0
  end
  cyc = cyc + 158 + eac(1, mode, reg)
end

-- ---- группа E: сдвиги и ротации ----
function H.op_shift_reg(op)
  local s = band(rshift(op, 6), 3)
  local kind = band(rshift(op, 3), 3)
  local left = band(op, 0x100) ~= 0
  local cr = band(rshift(op, 9), 7)
  local cnt
  if band(op, 0x20) ~= 0 then
    cnt = band(D[cr], 63)
  else
    cnt = cr
    if cnt == 0 then cnt = 8 end
  end
  local reg = band(op, 7)
  local v = D[reg]
  if s < 2 then v = band(v, MSK[s]) end
  setd(reg, s, do_shift(kind, left, s, v, cnt))
  cyc = cyc + ((s == 2) and 8 or 6) + 2 * cnt
end

function H.op_shift_mem(op)
  local kind = band(rshift(op, 9), 3)
  local left = band(op, 0x100) ~= 0
  local mode, reg = band(rshift(op, 3), 7), band(op, 7)
  local v = ea_load(mode, reg, 1)
  ea_store(1, do_shift(kind, left, 1, v, 1))
  cyc = cyc + 8 + eac(1, mode, reg)
end

-- ===================== таблица диспетчеризации =====================
H.bitops_dyn = { [0] = make_bit(0, true), make_bit(1, true), make_bit(2, true), make_bit(3, true) }
H.bitops_imm = { [0] = make_bit(0, false), make_bit(1, false), make_bit(2, false), make_bit(3, false) }

H.h_ori_ccr,  H.h_ori_sr = make_ccr(bor, false),  make_ccr(bor, true)
H.h_andi_ccr, H.h_andi_sr = make_ccr(band, false), make_ccr(band, true)
H.h_eori_ccr, H.h_eori_sr = make_ccr(bxor, false), make_ccr(bxor, true)

H.h_addq, H.h_subq = make_q(true), make_q(false)
H.h_or, H.h_and, H.h_add, H.h_sub, H.h_cmp, H.h_eor =
  make_alu(f_or, true), make_alu(f_and, true), make_alu(f_add, true),
  make_alu(f_sub, true), make_alu(f_cmp, false), make_alu(f_eor, true)
H.h_addx, H.h_subx = make_x(f_addx), make_x(f_subx)
H.h_abcd, H.h_sbcd = make_bcd(bcd_add), make_bcd(bcd_sub)

local function classify(op)
  local g = rshift(op, 12)
  local mode = band(rshift(op, 3), 7)

  if g == 0 then
    if band(op, 0x138) == 0x108 then return H.op_movep end
    if band(op, 0x100) ~= 0 then return H.bitops_dyn[band(rshift(op, 6), 3)] end
    local hi = band(op, 0xF00)
    if hi == 0x800 then return H.bitops_imm[band(rshift(op, 6), 3)] end
    if op == 0x003C then return H.h_ori_ccr elseif op == 0x007C then return H.h_ori_sr
    elseif op == 0x023C then return H.h_andi_ccr elseif op == 0x027C then return H.h_andi_sr
    elseif op == 0x0A3C then return H.h_eori_ccr elseif op == 0x0A7C then return H.h_eori_sr end
    if band(rshift(op, 6), 3) == 3 then return H.illegal end
    if hi == 0x000 then return H.h_ori elseif hi == 0x200 then return H.h_andi
    elseif hi == 0x400 then return H.h_subi elseif hi == 0x600 then return H.h_addi
    elseif hi == 0xA00 then return H.h_eori elseif hi == 0xC00 then return H.h_cmpi end
    return H.illegal

  elseif g == 1 or g == 2 or g == 3 then
    return H.op_move

  elseif g == 4 then
    if op == 0x4AFC then return H.illegal end
    if band(op, 0xF1C0) == 0x41C0 then return H.op_lea end
    if band(op, 0xF1C0) == 0x4180 then return H.op_chk end
    local hi = band(op, 0xFF00)
    local sz = band(rshift(op, 6), 3)
    if hi == 0x4E00 then
      if band(op, 0xFFF0) == 0x4E40 then return H.op_trap
      elseif band(op, 0xFFF8) == 0x4E50 then return H.op_link
      elseif band(op, 0xFFF8) == 0x4E58 then return H.op_unlk
      elseif band(op, 0xFFF8) == 0x4E60 then return H.op_move_to_usp
      elseif band(op, 0xFFF8) == 0x4E68 then return H.op_move_from_usp
      elseif op == 0x4E70 then return H.op_reset
      elseif op == 0x4E71 then return H.op_nop
      elseif op == 0x4E72 then return H.op_stop
      elseif op == 0x4E73 then return H.op_rte
      elseif op == 0x4E75 then return H.op_rts
      elseif op == 0x4E76 then return H.op_trapv
      elseif op == 0x4E77 then return H.op_rtr
      elseif band(op, 0xFFC0) == 0x4E80 then return H.op_jsr
      elseif band(op, 0xFFC0) == 0x4EC0 then return H.op_jmp end
      return H.illegal
    elseif hi == 0x4800 or hi == 0x4C00 then
      if band(op, 0xFFF8) == 0x4880 then return H.op_ext_w
      elseif band(op, 0xFFF8) == 0x48C0 then return H.op_ext_l
      elseif band(op, 0xFFC0) == 0x4800 then return H.op_nbcd
      elseif band(op, 0xFFF8) == 0x4840 then return H.op_swap
      elseif band(op, 0xFFC0) == 0x4840 then return H.op_pea
      elseif band(op, 0xFB80) == 0x4880 then return H.op_movem end
      return H.illegal
    elseif sz == 3 then
      if hi == 0x4000 then return H.op_move_from_sr
      elseif hi == 0x4400 then return H.op_move_to_ccr
      elseif hi == 0x4600 then return H.op_move_to_sr
      elseif hi == 0x4A00 then return H.op_tas end
      return H.illegal
    else
      if hi == 0x4000 then return H.op_negx elseif hi == 0x4200 then return H.op_clr
      elseif hi == 0x4400 then return H.op_neg elseif hi == 0x4600 then return H.op_not
      elseif hi == 0x4A00 then return H.op_tst end
      return H.illegal
    end

  elseif g == 5 then
    if band(op, 0xC0) == 0xC0 then
      if mode == 1 then return H.op_dbcc end
      return H.op_scc
    end
    if band(op, 0x100) == 0 then return H.h_addq end
    return H.h_subq

  elseif g == 6 then
    local c = band(rshift(op, 8), 15)
    if c == 1 then return H.op_bsr end
    return H.op_bcc

  elseif g == 7 then
    if band(op, 0x100) == 0 then return H.op_moveq end
    return H.illegal

  elseif g == 8 then
    local o = band(op, 0x1C0)
    if o == 0xC0 then return H.op_divu elseif o == 0x1C0 then return H.op_divs end
    if band(op, 0x1F0) == 0x100 then return H.h_sbcd end
    return H.h_or

  elseif g == 9 or g == 13 then
    local o = band(rshift(op, 6), 7)
    if o == 3 or o == 7 then
      if g == 9 then return H.op_suba end
      return H.op_adda
    end
    if band(op, 0x130) == 0x100 then
      if g == 9 then return H.h_subx end
      return H.h_addx
    end
    if g == 9 then return H.h_sub end
    return H.h_add

  elseif g == 10 then
    return H.line_a

  elseif g == 11 then
    local o = band(rshift(op, 6), 7)
    if o == 3 or o == 7 then return H.op_cmpa end
    if band(op, 0x100) ~= 0 then
      if mode == 1 then return H.op_cmpm end
      return H.h_eor
    end
    return H.h_cmp

  elseif g == 12 then
    local o = band(op, 0x1C0)
    if o == 0xC0 then return H.op_mulu elseif o == 0x1C0 then return H.op_muls end
    if band(op, 0x1F0) == 0x100 then return H.h_abcd end
    local e = band(op, 0x1F8)
    if e == 0x140 or e == 0x148 or e == 0x188 then return H.op_exg end
    return H.h_and

  elseif g == 14 then
    if band(op, 0xC0) == 0xC0 then
      if band(op, 0x800) == 0 then return H.op_shift_mem end
      return H.illegal
    end
    return H.op_shift_reg
  end

  return H.line_f
end

local ops = {}
for op = 0, 65535 do ops[op] = classify(op) end

-- ===================== публичный интерфейс =====================
function m68k.reset()
  ffi.fill(cpu, ffi.sizeof(cpu), 0)
  srh = 0x2700
  X, N, Z, V, C = 0, 0, 0, 0, 0
  other_sp, stopped, irq, cyc = 0, false, 0, 0
  A[7] = bus.read32(0x000000)                      -- вектор 0: начальный SSP
  pc = band(bus.read32(0x000004), 0xFFFFFF)        -- вектор 1: начальный PC
  cpu.pc, cpu.sr = pc, 0x2700
  m68k.total_cycles = 0
  m68k.illegal_count = 0
end

-- VDP сообщает текущий уровень IRQ (0 = нет)
function m68k.set_irq(level)
  irq = level
  cpu.irq = level
end

-- Исполнить >= budget тактов, вернуть реально потраченные
function m68k.run(budget)
  cyc = 0
  while cyc < budget do
    if irq ~= 0 and irq > band(rshift(srh, 8), 7) then service_irq(irq) end
    if stopped then
      cyc = budget                                  -- STOP: ждём прерывания, время идёт
    else
      local op = read16(pc)
      pc = pc + 2
      ops[op](op)
    end
  end
  cpu.pc = pc
  cpu.sr = get_sr()
  cpu.stopped = stopped and 1 or 0
  m68k.total_cycles = m68k.total_cycles + cyc
  return cyc
end

return m68k
