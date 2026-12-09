-- audio.lua: звук Mega Drive (Этап 5): YM2612 (FM + DAC) и SN76489 (PSG) → love.audio.newQueueableSource
--
-- Чип работает на «родной» частоте ≈ 53267 Гц (master/1008), main вызывает audio.run_line() на каждой строке
-- (≈3.39 отсчёта на строку), поэтому таймеры YM и PCM-вставки идут синхронно с эмулируемым временем.
-- Затем поток линейно ресемплируется в 44100 Гц и отдаётся чанками по 512 кадров.
--
-- YM2612: 6 каналов x 4 оператора, 8 алгоритмов, обратная связь, огибающая (AR/D1R/SL/D2R/RR, KS),
--         детюн, MUL, TL, режим 3-го канала (раздельные частоты), таймеры A/B, DAC, панорама.
--         Не реализованы: LFO (AM/PM), SSG-EG, точность до бита (13-битный выход ЦАП, мультиплексирование).
-- PSG:    3 тона + шум (белый/периодический), 2 дБ на шаг громкости.
local ffi = require("ffi")
local bit = require("bit")
local band, bor, bxor, lshift, rshift, arshift = bit.band, bit.bor, bit.bxor, bit.lshift, bit.rshift, bit.arshift
local floor = math.floor

local audio = {}
audio.SAMPLE_RATE = 44100

local OUT_RATE    = 44100
local NATIVE_RATE = 53693175 / 1008            -- NTSC
local SPL         = 3420 / 1008                -- отсчётов YM на строку (не зависит от региона)
local step_ratio  = NATIVE_RATE / OUT_RATE

-- ===================== таблицы YM =====================
local logsin = ffi.new("uint16_t[256]")
for i = 0, 255 do
  logsin[i] = floor(-math.log(math.sin((i + 0.5) * math.pi / 512)) / math.log(2) * 256 + 0.5)
end
local expt = ffi.new("int16_t[8192]")
for i = 0, 8191 do expt[i] = floor(4095 * 2 ^ (-i / 256) + 0.5) end

local dt_raw = {
  { 0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,2,2,2,2,2,3,3,3,4,4,4,5,5,6,6,7 },
  { 1,1,1,1,2,2,2,2,2,3,3,3,4,4,4,5,5,6,6,7,8,8,9,10,11,12,13,14,16,16,16,16 },
  { 2,2,2,2,2,3,3,3,4,4,4,5,5,6,6,7,8,8,9,10,11,12,13,14,16,17,19,20,22,22,22,22 },
}
local dt_tab = ffi.new("int16_t[128]")           -- [dt(0..3)*32 + kc]
for d = 1, 3 do for k = 0, 31 do dt_tab[d * 32 + k] = dt_raw[d][k + 1] end end

local incpat = ffi.new("uint8_t[32]", {
  0,1,0,1,0,1,0,1,
  0,1,0,1,1,1,0,1,
  0,1,1,1,0,1,1,1,
  0,1,1,1,1,1,1,1 })

local op_map = { [0] = 0, 2, 1, 3 }              -- смещение регистра (0,4,8,C) → логический оператор OP1..OP4

-- ===================== состояние YM =====================
local N = 24
local phase = ffi.new("int32_t[24]")
local inc   = ffi.new("int32_t[24]")
local env   = ffi.new("int32_t[24]")
local state = ffi.new("uint8_t[24]")             -- 0 attack, 1 decay, 2 sustain, 3 release
local kon   = ffi.new("uint8_t[24]")
local dt_r, mul_r, tlx = ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"), ffi.new("int32_t[24]")
local ks_r, ar_r, d1_r, d2_r, sl_r, rr_r =
  ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"),
  ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]")
local rate_ar, rate_d1, rate_d2, rate_rr = ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]"), ffi.new("uint8_t[24]")
local sl_level = ffi.new("int32_t[24]")

local fnum, block = ffi.new("uint16_t[6]"), ffi.new("uint8_t[6]")
local alg, fb = ffi.new("uint8_t[6]"), ffi.new("uint8_t[6]")
local panl, panr = ffi.new("uint8_t[6]"), ffi.new("uint8_t[6]")
local fb1, fb2 = ffi.new("int32_t[6]"), ffi.new("int32_t[6]")
local sp_fnum, sp_block = ffi.new("uint16_t[3]"), ffi.new("uint8_t[3]")   -- режим 3-го канала: OP1..OP3

local ym_addr0, ym_addr1 = 0, 0
local fn_latch, sp_latch = 0, 0
local ta, tb = 0, 0
local ta_cnt, tb_cnt, tb_div = 0, 0, 0
local reg27 = 0
local ym_status = 0
local dac_en, dac_val = false, 0
local eg_cnt, eg_div = 1, 0

local function kc_of(ch, op)
  local fn, blk = fnum[ch], block[ch]
  if ch == 2 and band(reg27, 0xC0) ~= 0 and op < 3 then fn, blk = sp_fnum[op], sp_block[op] end
  local f11, f10, f9, f8 = band(rshift(fn, 10), 1), band(rshift(fn, 9), 1), band(rshift(fn, 8), 1), band(rshift(fn, 7), 1)
  local note = f11 * 2 + ((f11 == 1) and bor(f10, bor(f9, f8)) or band(f10, band(f9, f8)))
  return blk * 4 + note, fn, blk
end

local function calc_rate(r, k)
  if r == 0 then return 0 end
  local v = 2 * r + k
  if v > 63 then v = 63 end
  return v
end

local function recalc_op(ch, op)
  local i = ch * 4 + op
  local kc, fn, blk = kc_of(ch, op)
  -- приращение фазы
  local base = rshift(lshift(fn, blk), 1)
  local d = band(dt_r[i], 3)
  if d ~= 0 then
    local delta = dt_tab[d * 32 + kc]
    if band(dt_r[i], 4) ~= 0 then base = base - delta else base = base + delta end
  end
  base = band(base, 0x1FFFF)
  local m = mul_r[i]
  if m == 0 then base = rshift(base, 1) else base = base * m end
  inc[i] = base
  -- скорости огибающей
  local ksv = rshift(kc, 3 - ks_r[i])
  rate_ar[i] = calc_rate(ar_r[i], ksv)
  rate_d1[i] = calc_rate(d1_r[i], ksv)
  rate_d2[i] = calc_rate(d2_r[i], ksv)
  local rv = 4 * rr_r[i] + 2 + ksv; if rv > 63 then rv = 63 end
  rate_rr[i] = rv
  sl_level[i] = (sl_r[i] == 15) and 0x3E0 or lshift(sl_r[i], 5)
end

local function recalc_ch(ch) for op = 0, 3 do recalc_op(ch, op) end end

local function key_on(i)
  if kon[i] == 0 then
    kon[i] = 1
    phase[i] = 0
    if rate_ar[i] >= 62 then env[i] = 0; state[i] = 1 else state[i] = 0 end
  end
end
local function key_off(i)
  if kon[i] ~= 0 then kon[i] = 0; state[i] = 3 end
end

local function ym_reset_state()
  ffi.fill(phase, 96, 0); ffi.fill(inc, 96, 0); ffi.fill(state, 24, 3); ffi.fill(kon, 24, 0)
  for i = 0, 23 do env[i] = 1023; dt_r[i] = 0; mul_r[i] = 0; tlx[i] = 127 * 8
    ks_r[i] = 0; ar_r[i] = 0; d1_r[i] = 0; d2_r[i] = 0; sl_r[i] = 0; rr_r[i] = 0
    rate_ar[i], rate_d1[i], rate_d2[i], rate_rr[i], sl_level[i] = 0, 0, 0, 0, 0 end
  for c = 0, 5 do fnum[c] = 0; block[c] = 0; alg[c] = 0; fb[c] = 0; panl[c] = 1; panr[c] = 1; fb1[c] = 0; fb2[c] = 0 end
  for c = 0, 5 do recalc_ch(c) end
  ym_addr0, ym_addr1, fn_latch, sp_latch = 0, 0, 0, 0
  ta, tb, ta_cnt, tb_cnt, tb_div, reg27, ym_status = 0, 0, 0, 0, 0, 0, 0
  dac_en, dac_val = false, 0
  eg_cnt, eg_div = 1, 0
end

local function ym_reg_write(p, a, v)
  if a < 0x30 then
    if p ~= 0 then return end
    if a == 0x24 then ta = band(ta, 3) + lshift(v, 2)
    elseif a == 0x25 then ta = band(ta, 0x3FC) + band(v, 3)
    elseif a == 0x26 then tb = v
    elseif a == 0x27 then
      local old = reg27
      reg27 = v
      if band(v, 1) ~= 0 and band(old, 1) == 0 then ta_cnt = 1024 - ta end
      if band(v, 2) ~= 0 and band(old, 2) == 0 then tb_cnt = 256 - tb; tb_div = 0 end
      if band(v, 0x10) ~= 0 then ym_status = band(ym_status, 0xFE) end
      if band(v, 0x20) ~= 0 then ym_status = band(ym_status, 0xFD) end
      if band(old, 0xC0) ~= band(v, 0xC0) then recalc_ch(2) end
    elseif a == 0x28 then
      local c = band(v, 7)
      if c == 3 or c > 6 then return end
      if c >= 4 then c = c - 1 end
      for op = 0, 3 do
        local i = c * 4 + op
        if band(v, lshift(0x10, op)) ~= 0 then key_on(i) else key_off(i) end
      end
    elseif a == 0x2A then dac_val = v
    elseif a == 0x2B then dac_en = band(v, 0x80) ~= 0 end
    return
  end
  if a < 0xA0 then
    local c = band(a, 3)
    if c == 3 then return end
    local ch = c + 3 * p
    local op = op_map[band(rshift(a, 2), 3)]
    local i = ch * 4 + op
    local g = band(a, 0xF0)
    if g == 0x30 then dt_r[i] = band(rshift(v, 4), 7); mul_r[i] = band(v, 15)
    elseif g == 0x40 then tlx[i] = band(v, 127) * 8
    elseif g == 0x50 then ks_r[i] = rshift(v, 6); ar_r[i] = band(v, 31)
    elseif g == 0x60 then d1_r[i] = band(v, 31)
    elseif g == 0x70 then d2_r[i] = band(v, 31)
    elseif g == 0x80 then sl_r[i] = rshift(v, 4); rr_r[i] = band(v, 15)
    else return end
    recalc_op(ch, op)
    return
  end
  local g = band(a, 0xFC)
  if g == 0xA0 then
    local c = band(a, 3)
    if c == 3 then return end
    local ch = c + 3 * p
    fnum[ch] = bor(lshift(band(fn_latch, 7), 8), v)
    block[ch] = band(rshift(fn_latch, 3), 7)
    recalc_ch(ch)
  elseif g == 0xA4 then
    fn_latch = v
  elseif g == 0xA8 and p == 0 then
    local c = band(a, 3)
    if c == 3 then return end
    local op = (c == 1) and 0 or ((c == 2) and 1 or 2)       -- A9→OP1, AA→OP2, A8→OP3
    sp_fnum[op] = bor(lshift(band(sp_latch, 7), 8), v)
    sp_block[op] = band(rshift(sp_latch, 3), 7)
    recalc_ch(2)
  elseif g == 0xAC and p == 0 then
    sp_latch = v
  elseif g == 0xB0 then
    local c = band(a, 3)
    if c == 3 then return end
    local ch = c + 3 * p
    alg[ch] = band(v, 7); fb[ch] = band(rshift(v, 3), 7)
  elseif g == 0xB4 then
    local c = band(a, 3)
    if c == 3 then return end
    local ch = c + 3 * p
    panl[ch] = band(rshift(v, 7), 1); panr[ch] = band(rshift(v, 6), 1)
  end
end

-- ===================== генерация YM =====================
local function eg_step(i)
  local st = state[i]
  local rate
  if st == 0 then rate = rate_ar[i] elseif st == 1 then rate = rate_d1[i]
  elseif st == 2 then rate = rate_d2[i] else rate = rate_rr[i] end
  if rate == 0 then return end
  local hi = rshift(rate, 2)
  local n
  if hi >= 12 then
    n = lshift(band(rate, 3) + 1, hi - 12)
    if hi == 15 then n = 8 end
  else
    local sh = 11 - hi
    if band(eg_cnt, lshift(1, sh) - 1) ~= 0 then return end
    n = incpat[band(rate, 3) * 8 + band(rshift(eg_cnt, sh), 7)]
    if n == 0 then return end
  end
  local e = env[i]
  if st == 0 then
    e = e + arshift((-e - 1) * n, 4)
    if e <= 0 then e = 0; state[i] = 1 end
  elseif st == 1 then
    e = e + n
    if e >= sl_level[i] then state[i] = 2 end
    if e > 1023 then e = 1023 end
  else
    e = e + n
    if e > 1023 then e = 1023 end
  end
  env[i] = e
end

local function opcalc(i, mod)
  local att = env[i] + tlx[i]
  if att > 1023 then att = 1023 end
  local ph = band(rshift(phase[i], 10) + mod, 1023)
  local idx = band(ph, 255)
  if band(ph, 256) ~= 0 then idx = 255 - idx end
  local lvl = logsin[idx] + lshift(att, 2)
  if lvl > 8191 then lvl = 8191 end
  local o = expt[lvl]
  if band(ph, 512) ~= 0 then return -o end
  return o
end

local function channel_out(ch)
  local o1, o2, o3, o4 = ch * 4, ch * 4 + 1, ch * 4 + 2, ch * 4 + 3
  if env[o1] >= 1020 and env[o2] >= 1020 and env[o3] >= 1020 and env[o4] >= 1020 then return 0 end
  local f = fb[ch]
  local m1 = 0
  if f ~= 0 then m1 = arshift(fb1[ch] + fb2[ch], 9 - f) end
  local out1 = opcalc(o1, m1)
  fb2[ch] = fb1[ch]; fb1[ch] = out1
  local a = alg[ch]
  local out
  if a == 0 then
    out = opcalc(o4, arshift(opcalc(o3, arshift(opcalc(o2, arshift(out1, 1)), 1)), 1))
  elseif a == 1 then
    out = opcalc(o4, arshift(opcalc(o3, arshift(out1 + opcalc(o2, 0), 1)), 1))
  elseif a == 2 then
    out = opcalc(o4, arshift(out1 + opcalc(o3, arshift(opcalc(o2, 0), 1)), 1))
  elseif a == 3 then
    out = opcalc(o4, arshift(opcalc(o2, arshift(out1, 1)) + opcalc(o3, 0), 1))
  elseif a == 4 then
    out = opcalc(o2, arshift(out1, 1)) + opcalc(o4, arshift(opcalc(o3, 0), 1))
  elseif a == 5 then
    local m = arshift(out1, 1)
    out = opcalc(o2, m) + opcalc(o3, m) + opcalc(o4, m)
  elseif a == 6 then
    out = opcalc(o2, arshift(out1, 1)) + opcalc(o3, 0) + opcalc(o4, 0)
  else
    out = out1 + opcalc(o2, 0) + opcalc(o3, 0) + opcalc(o4, 0)
  end
  if out > 8191 then out = 8191 elseif out < -8192 then out = -8192 end
  return out
end

-- ===================== PSG =====================
local ptone, pvol, pcnt, pff = ffi.new("uint16_t[4]"), ffi.new("uint8_t[4]"), ffi.new("int32_t[4]"), ffi.new("uint8_t[4]")
local pnoise, plfsr = 0, 0x8000
local platch_ch, platch_vol = 0, false
local pnout = 0
local pacc = 0
local vt = ffi.new("float[16]")
for i = 0, 14 do vt[i] = 1800 * 0.7943282347 ^ i end
vt[15] = 0

local function psg_reset_state()
  for i = 0, 3 do ptone[i] = 0; pvol[i] = 15; pcnt[i] = 1; pff[i] = 0 end
  pnoise, plfsr, platch_ch, platch_vol, pnout, pacc = 0, 0x8000, 0, false, 0, 0
end

function audio.psg_write(v)
  v = band(v, 0xFF)
  if band(v, 0x80) ~= 0 then
    platch_ch = band(rshift(v, 5), 3)
    platch_vol = band(v, 0x10) ~= 0
    local d = band(v, 15)
    if platch_vol then pvol[platch_ch] = d
    elseif platch_ch < 3 then ptone[platch_ch] = bor(band(ptone[platch_ch], 0x3F0), d)
    else pnoise = band(d, 7); plfsr = 0x8000 end
  else
    if platch_vol then pvol[platch_ch] = band(v, 15)
    elseif platch_ch < 3 then ptone[platch_ch] = bor(band(ptone[platch_ch], 15), lshift(band(v, 0x3F), 4))
    else pnoise = band(v, 7); plfsr = 0x8000 end
  end
end

local PSG_TICKS = (3579545 / 16) / NATIVE_RATE        -- ≈4.2 тика PSG на отсчёт YM

local function psg_tick()
  for c = 0, 2 do
    pcnt[c] = pcnt[c] - 1
    if pcnt[c] <= 0 then
      local p = ptone[c]; if p == 0 then p = 1 end
      pcnt[c] = p
      pff[c] = 1 - pff[c]
    end
  end
  pcnt[3] = pcnt[3] - 1
  if pcnt[3] <= 0 then
    local r = band(pnoise, 3)
    if r == 0 then pcnt[3] = 16 elseif r == 1 then pcnt[3] = 32 elseif r == 2 then pcnt[3] = 64
    else pcnt[3] = (ptone[2] == 0) and 1 or ptone[2] end
    pff[3] = 1 - pff[3]
    if pff[3] == 1 then
      local fbk
      if band(pnoise, 4) ~= 0 then
        local t = band(plfsr, 9)
        fbk = (t == 0 or t == 9) and 0 or 1
      else fbk = band(plfsr, 1) end
      plfsr = bor(rshift(plfsr, 1), lshift(fbk, 15))
      pnout = band(plfsr, 1)
    end
  end
end

local function psg_sample(div)
  if pvol[0] == 15 and pvol[1] == 15 and pvol[2] == 15 and pvol[3] == 15 then return 0 end
  pacc = pacc + PSG_TICKS * div
  local n = floor(pacc)
  pacc = pacc - n
  local sum, cntn = 0, 0
  for _ = 1, n do
    psg_tick()
    local s = 0
    for c = 0, 2 do
      local a = vt[pvol[c]]
      if pff[c] == 1 then s = s + a else s = s - a end
    end
    local a = vt[pvol[3]]
    if pnout == 1 then s = s + a else s = s - a end
    sum = sum + s; cntn = cntn + 1
  end
  if cntn == 0 then return 0 end
  return sum / cntn * 0.5
end

-- ===================== вывод =====================
local CH = 512
local obuf = ffi.new("int16_t[?]", CH * 2)
local opos = 0
local pl, pr = 0, 0              -- предыдущий отсчёт YM
local rpos = 0
local sd, source = nil, nil
local dropped, queued_chunks = 0, 0
audio.enabled = true

local function flush_chunk()
  if not source then opos = 0; return end
  if source:getFreeBufferCount() > 0 then
    ffi.copy(sd:getFFIPointer(), obuf, CH * 4)
    source:queue(sd)
    queued_chunks = queued_chunks + 1
    if not source:isPlaying() and queued_chunks >= 3 then source:play() end
  else
    dropped = dropped + 1
  end
  opos = 0
end

local lastL, lastR = 0, 0
local qdiv, qctr, hold_l, hold_r = 1, 0, 0, 0     -- качество: 1 полное, 2 половинное, 4 четверть
local muted = false
function audio._last() return lastL, lastR end

local function timers_only()
  if band(reg27, 1) ~= 0 then
    ta_cnt = ta_cnt - 1
    if ta_cnt <= 0 then
      ta_cnt = 1024 - ta
      if band(reg27, 4) ~= 0 then ym_status = bor(ym_status, 1) end
    end
  end
  if band(reg27, 2) ~= 0 then
    tb_div = tb_div + 1
    if tb_div >= 16 then
      tb_div = 0
      tb_cnt = tb_cnt - 1
      if tb_cnt <= 0 then
        tb_cnt = 256 - tb
        if band(reg27, 8) ~= 0 then ym_status = bor(ym_status, 2) end
      end
    end
  end
end

local function gen_sample()
  if muted then timers_only(); return end
  -- огибающие (каждые 3 отсчёта)
  eg_div = eg_div + 1
  if eg_div == 3 then
    eg_div = 0
    eg_cnt = band(eg_cnt + 1, 0xFFFF)
    for i = 0, 23 do if not (state[i] == 3 and env[i] >= 1023) then eg_step(i) end end
  end
  -- таймеры
  if band(reg27, 1) ~= 0 then
    ta_cnt = ta_cnt - 1
    if ta_cnt <= 0 then
      ta_cnt = 1024 - ta
      if band(reg27, 4) ~= 0 then ym_status = bor(ym_status, 1) end
    end
  end
  if band(reg27, 2) ~= 0 then
    tb_div = tb_div + 1
    if tb_div >= 16 then
      tb_div = 0
      tb_cnt = tb_cnt - 1
      if tb_cnt <= 0 then
        tb_cnt = 256 - tb
        if band(reg27, 8) ~= 0 then ym_status = bor(ym_status, 2) end
      end
    end
  end
  qctr = qctr + 1
  local cl, cr
  if qctr >= qdiv then
    qctr = 0
    -- фазы (за qdiv отсчётов сразу); молчащие операторы пропускаем
    for i = 0, 23 do
      if env[i] < 1023 then phase[i] = band(phase[i] + inc[i] * qdiv, 0xFFFFF) end
    end
    -- каналы
    local L, R = 0, 0
    for ch = 0, 5 do
      local o
      if ch == 5 and dac_en then o = (dac_val - 128) * 64 else o = channel_out(ch) end
      if panl[ch] ~= 0 then L = L + o end
      if panr[ch] ~= 0 then R = R + o end
    end
    local p = psg_sample(qdiv)
    cl = L * 0.6 + p
    cr = R * 0.6 + p
    if cl > 32767 then cl = 32767 elseif cl < -32768 then cl = -32768 end
    if cr > 32767 then cr = 32767 elseif cr < -32768 then cr = -32768 end
    hold_l, hold_r = cl, cr
  else
    cl, cr = hold_l, hold_r
  end
  lastL, lastR = cl, cr
  -- ресемплинг (линейный) в OUT_RATE
  while rpos <= 1 do
    obuf[opos * 2]     = pl + (cl - pl) * rpos
    obuf[opos * 2 + 1] = pr + (cr - pr) * rpos
    opos = opos + 1
    if opos >= CH then flush_chunk() end
    rpos = rpos + step_ratio
  end
  rpos = rpos - 1
  pl, pr = cl, cr
end

-- ===================== публичный интерфейс =====================
local line_acc = 0
audio._gen = gen_sample          -- для тестов: один отсчёт YM+PSG

function audio.init()
  ym_reset_state(); psg_reset_state()
  if love and love.audio and love.sound then
    sd = love.sound.newSoundData(CH, OUT_RATE, 16, 2)
    source = love.audio.newQueueableSource(OUT_RATE, 16, 2, 16)
  end
end

function audio.reset()
  ym_reset_state(); psg_reset_state()
  opos, rpos, pl, pr, line_acc, queued_chunks = 0, 0, 0, 0, 0, 0
  if source then source:stop() end
end

function audio.set_region(pal)
  NATIVE_RATE = (pal and 53203424 or 53693175) / 1008
  step_ratio = NATIVE_RATE / OUT_RATE
  PSG_TICKS = (3579545 / 16) / NATIVE_RATE
end

-- YM2612: port 0..3 (A0, D0, A1, D1)
function audio.ym_write(port, v)
  if port == 0 then ym_addr0 = v
  elseif port == 1 then ym_reg_write(0, ym_addr0, v)
  elseif port == 2 then ym_addr1 = v
  else ym_reg_write(1, ym_addr1, v) end
end
function audio.ym_read(port) return ym_status end
function audio.ym_reset() ym_reset_state() end

-- Вызывается main на каждой строке
function audio.run_line()
  if not audio.enabled then return end
  line_acc = line_acc + SPL
  while line_acc >= 1 do
    line_acc = line_acc - 1
    gen_sample()
  end
end

function audio.end_frame() end

-- Режимы качества: 0 «синтез выключен» (таймеры YM идут, звука нет), 1 полное, 2 половинное, 4 четверть частоты
local MODES = { 1, 2, 4, 0 }
local mode_i = 1
function audio.cycle_quality()
  mode_i = mode_i % #MODES + 1
  local m = MODES[mode_i]
  muted = (m == 0)
  if m ~= 0 then qdiv = m end
  qctr = 0
  return audio.quality_name()
end
function audio.set_quality(i)
  mode_i = i
  local m = MODES[mode_i]
  muted = (m == 0)
  if m ~= 0 then qdiv = m end
  qctr = 0
end
function audio.quality_name()
  local m = MODES[mode_i]
  if m == 0 then return "muted" elseif m == 1 then return "full" elseif m == 2 then return "1/2" end
  return "1/4"
end

function audio.stats() return queued_chunks, dropped end

return audio
