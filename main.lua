-- LuaDrive — main.lua: точка входа LÖVE, главный цикл синхронизации M68K / Z80 / VDP
--
-- Запуск:   love megadrive [путь/к/игре.bin]      либо перетащите ROM в окно.
-- Управление: см. input.lua. Игрок 1: стрелки, Z=A, X=B, C=C, A=X, S=Y, D=Z, Q=Mode, Enter=Start;
--             игрок 2: I/K/J/L, U=A, O=B, P=C, 7/8/9=X/Y/Z, 0=Mode, правый Shift=Start. Геймпады подхватываются сами.
--           F1 HUD · F2 тест-картинка · F3 3/6 кнопок (Shift+F3 — порт 2) · F4 управление · F5 сброс · F6 качество звука · F7 frameskip · F8 профайлер · Esc выход

-- JIT: эмулятор порождает тысячи трасс и много машинного кода, а лимиты LuaJIT по умолчанию (кэш 512 КБ,
-- 1000 трасс) приводят к постоянным сбросам кэша и «компиляционным штормам». Поднимаем лимиты до старта.
local jit_text = "no JIT"
if jit and jit.status then
  if jit.opt then
    pcall(jit.opt.start, "maxtrace=8000", "maxrecord=20000", "maxirconst=2000", "maxside=1000",
          "maxsnap=2000", "hotloop=40", "sizemcode=64", "maxmcode=16384")
  end
  jit_text = (jit.version or "LuaJIT") .. (jit.status() and " ON" or " OFF!")
  print("[mdemu] " .. jit_text)
end

local ffi = require("ffi")

local rom   = require("rom")
local bus   = require("bus")
local vdp   = require("vdp")
local z80   = require("z80")
local pads  = require("ioports")      -- (не "io": это имя стандартной библиотеки Lua)
local audio = require("audio")
local m68k  = require("m68k")
local input = require("input")

-- ===================== тайминг =====================
-- Все частоты выводятся из мастер-тактов: M68K = master/7, Z80 = master/15.
-- Строка = 3420 мастер-тактов (H32 и H40), из них активная часть = 2560.
local MASTER_NTSC, MASTER_PAL = 53693175, 53203424
local LINE_MCLK, ACTIVE_MCLK  = 3420, 2560
local M68K_DIV,  Z80_DIV      = 7, 15

local M68K_A = ACTIVE_MCLK / M68K_DIV                  -- 365.714 тактов до HBlank
local M68K_B = (LINE_MCLK - ACTIVE_MCLK) / M68K_DIV    -- 122.857 тактов HBlank
local Z80_A  = ACTIVE_MCLK / Z80_DIV                   -- 170.667
local Z80_B  = (LINE_MCLK - ACTIVE_MCLK) / Z80_DIV     --  57.333

local FB_W, FB_H = 320, 224

-- ===================== состояние =====================
local imageData, image, fbptr
local running     = false
local lines       = 262
local frame_time  = 1 / 59.9227
local acc         = 0
local frame_ready = false
local m68k_credit, z80_credit = 0, 0
local frameskip, emu_count, profiling = 0, 0, false
local hud_text2, draw_frames, draw_fps = "", 0, 0

local rom_name, rom_info = nil, nil
local status_msg = "Drag & drop a ROM here (.bin .md .gen .smd)   |   F4: controls"
local show_hud   = true
local hud_text   = ""
local hud_frames, hud_t0, hud_fps = 0, 0, 0
local sram_timer = 0

-- ===================== главный цикл: строка / кадр =====================
-- Бюджет тактов копится как дробное число; M68K/Z80 исполняют инструкции целиком и возвращают
-- реально потраченное (с небольшим «перелётом»), перелёт вычитается из следующего бюджета —
-- так среднее число тактов на строку и на кадр остаётся точным без накопления дрейфа.
local function run_m68k(c)
  m68k_credit = m68k_credit + c
  if m68k_credit >= 1 then
    m68k_credit = m68k_credit - m68k.run(m68k_credit)
  end
end

local function run_z80(c)
  if z80.busreq or z80.reset_asserted then z80_credit = 0; return end   -- Z80 остановлен
  z80_credit = z80_credit + c
  if z80_credit >= 1 then
    z80_credit = z80_credit - z80.run(z80_credit)
  end
end

local function run_frame(render)
  pads.new_frame()
  vdp.begin_frame()
  for line = 0, lines - 1 do
    vdp.begin_line(line)
    z80.irq_line = false                            -- INT Z80 держится одну строку
    run_m68k(M68K_A); run_z80(Z80_A)               -- активная часть строки
    if render and line < vdp.height then vdp.render_line(line) end
    vdp.enter_hblank(line)                          -- HBlank флаг, HINT-счётчик, VINT
    if line == vdp.height then z80.irq_line = true end   -- VBlank → прерывание Z80
    run_m68k(M68K_B); run_z80(Z80_B)               -- HBlank (тут CPU обрабатывает HINT/VINT)
    audio.run_line()                                -- ≈3.39 отсчёта YM2612/PSG на строку
  end
  audio.end_frame()
end

-- Профилируемый вариант (F8): то же самое, но с замерами по подсистемам (≈2000 вызовов таймера на кадр)
local prof = ffi.new("double[4]")                  -- 0 M68K, 1 Z80, 2 VDP, 3 звук (секунды, накопительно)
local prof_frames = 0
local now

local function run_frame_prof(render)
  pads.new_frame()
  vdp.begin_frame()
  for line = 0, lines - 1 do
    vdp.begin_line(line)
    z80.irq_line = false
    local t1 = now()
    run_m68k(M68K_A)
    local t2 = now()
    run_z80(Z80_A)
    local t3 = now()
    if render and line < vdp.height then vdp.render_line(line) end
    local t4 = now()
    vdp.enter_hblank(line)
    if line == vdp.height then z80.irq_line = true end
    run_m68k(M68K_B)
    local t5 = now()
    run_z80(Z80_B)
    local t6 = now()
    audio.run_line()
    local t7 = now()
    prof[0] = prof[0] + (t2 - t1) + (t5 - t4)
    prof[1] = prof[1] + (t3 - t2) + (t6 - t5)
    prof[2] = prof[2] + (t4 - t3)
    prof[3] = prof[3] + (t7 - t6)
  end
  audio.end_frame()
  prof_frames = prof_frames + 1
end

-- ===================== загрузка ROM / сброс =====================
local function basename(path)
  return (path:gsub("\\", "/"):match("([^/]+)$")) or path
end

local function sram_filename() return (rom_name or "rom") .. ".srm" end

local function save_sram()
  local s, size = bus.get_sram()
  if s and bus.sram_dirty then
    love.filesystem.write(sram_filename(), ffi.string(s, size))
    bus.sram_dirty = false
  end
end

local function reset_machine()
  bus.reset()
  z80.power_on()
  vdp.reset()
  audio.reset()
  pads.reset()
  m68k.reset()
  m68k_credit, z80_credit, acc = 0, 0, 0
  if rom_info then
    local sdata = love.filesystem.getInfo(sram_filename()) and love.filesystem.read(sram_filename())
    if sdata then bus.load_sram(sdata) end
  end
end

local function load_rom(data, name)
  save_sram()
  local buf, size, alloc, info = rom.load(data)
  if not buf then status_msg = "Error: " .. tostring(size); return false end

  rom_name, rom_info = basename(name or "rom"), info
  bus.attach_rom(buf, size, alloc, info)

  local pal = info.pal
  vdp.set_region(pal)
  audio.set_region(pal)
  lines = vdp.lines
  frame_time = 1 / ((pal and MASTER_PAL or MASTER_NTSC) / (LINE_MCLK * lines))
  pads.version = 0x20 + (info.overseas_flag == 1 and 0x80 or 0) + (pal and 0x40 or 0)

  reset_machine()
  vdp.debug_pattern = false           -- с ROM показываем настоящий рендер (F2 вернёт тест-картинку)
  running = true
  status_msg = ""
  local title = (info.title ~= "" and info.title or rom_name):gsub("%s+", " ")
  love.window.setTitle("LuaDrive: " .. title)
  return true
end

-- ===================== LÖVE callbacks =====================
function love.load(args)
  now = love.timer.getTime
  love.graphics.setDefaultFilter("nearest", "nearest")

  imageData = love.image.newImageData(FB_W, FB_H)
  fbptr = ffi.cast("uint32_t*", imageData:getFFIPointer())
  for i = 0, FB_W * FB_H - 1 do fbptr[i] = 0xFF000000 end
  image = love.graphics.newImage(imageData)

  vdp.set_framebuffer(fbptr)
  vdp.on_irq = m68k.set_irq
  m68k.irq_ack = vdp.irq_ack          -- CPU принял прерывание → VDP снимает запрос
  bus.init(vdp, z80, pads, audio)
  audio.init()

  input.init()                         -- клавиатура, геймпады, переназначение (F4)

  -- Без ROM тоже работаем: показываем тест-картинку, пока CPU/рендер не готовы
  vdp.reset(); z80.power_on(); vdp.set_region(false)

  -- ROM из командной строки (любой аргумент, который читается как файл ≥ 512 байт)
  if args then
    for i = #args, 1, -1 do
      local f = io.open(args[i], "rb")
      if f then
        local data = f:read("*a")
        f:close()
        if data and #data >= 0x200 then load_rom(data, args[i]); break end
      end
    end
  end
end

function love.filedropped(file)
  file:open("r")
  local data = file:read()
  file:close()
  load_rom(data, file:getFilename())
end

function love.update(dt)
  input.update()
  if input.menu_open then
    acc = 0                                           -- меню управления: эмуляция на паузе
  elseif running then
    acc = acc + dt
    if acc > frame_time * 3 then acc = frame_time * 3 end    -- не больше 3 кадров за update (плавный отклик при просадке)
    while acc >= frame_time do
      acc = acc - frame_time
      emu_count = emu_count + 1
      -- рисуем только последний кадр пачки (остальные никто не увидит) и учитываем ручной frameskip
      local render = (acc < frame_time) and (frameskip == 0 or emu_count % (frameskip + 1) == 0)
      if profiling then run_frame_prof(render) else run_frame(render) end
      if render then frame_ready = true end
      hud_frames = hud_frames + 1
    end
    sram_timer = sram_timer + dt
    if sram_timer > 2 then sram_timer = 0; save_sram() end
  elseif vdp.debug_pattern then
    -- Нет ROM: один раз рисуем тест-картинку
    if not frame_ready then
      for line = 0, FB_H - 1 do vdp.render_line(line) end
      frame_ready = true
    end
  end

  local t = love.timer.getTime()
  if t - hud_t0 >= 1 then
    local el = t - hud_t0
    hud_fps = hud_frames / el
    draw_fps = draw_frames / el
    hud_frames, draw_frames, hud_t0 = 0, 0, t
    local c = m68k.cpu
    hud_text = string.format("%s | emu %.1f fps | PC=%06X SR=%04X | Z80 %04X | illegal=%d",
      rom_name or "no ROM", hud_fps, c.pc, c.sr, z80.get_pc(), m68k.illegal_count)
    local pt = ""
    if profiling and prof_frames > 0 then
      pt = string.format(" | ms/frame: 68k %.1f z80 %.1f vdp %.1f snd %.1f",
        prof[0] / prof_frames * 1000, prof[1] / prof_frames * 1000, prof[2] / prof_frames * 1000, prof[3] / prof_frames * 1000)
      ffi.fill(prof, 32, 0); prof_frames = 0
    end
    hud_text2 = string.format("%s | draw %d | frameskip=%d | audio=%s drop=%d | pad=%d-btn pads=%d%s",
      jit_text, draw_fps, frameskip, audio.quality_name(), select(2, audio.stats()),
      pads.pad_type[0], input.gamepad_count(), pt)
  end
end

function love.draw()
  draw_frames = draw_frames + 1
  if frame_ready then image:replacePixels(imageData); frame_ready = false end
  local w, h = love.graphics.getDimensions()
  local s = math.min(w / FB_W, h / FB_H)
  local ox, oy = (w - FB_W * s) / 2, (h - FB_H * s) / 2
  love.graphics.setColor(1, 1, 1, 1)
  love.graphics.draw(image, ox, oy, 0, s, s)

  if status_msg ~= "" then
    love.graphics.setColor(0, 0, 0, 0.6)
    love.graphics.rectangle("fill", 0, h / 2 - 20, w, 40)
    love.graphics.setColor(1, 1, 1, 1)
    love.graphics.printf(status_msg, 0, h / 2 - 8, w, "center")
  end
  if show_hud then
    love.graphics.setColor(0, 0, 0, 0.6)
    love.graphics.rectangle("fill", 0, 0, w, 38)
    love.graphics.setColor(1, 1, 0.6, 1)
    love.graphics.print(hud_text, 6, 3)
    love.graphics.print(hud_text2, 6, 20)
  end
  input.draw()
end

function love.keypressed(key, scancode)
  if input.keypressed(scancode) then return end
  if scancode == "escape" then love.event.quit()
  elseif scancode == "f1" then show_hud = not show_hud
  elseif scancode == "f2" then vdp.debug_pattern = not vdp.debug_pattern; frame_ready = false
  elseif scancode == "f3" then
    local port = love.keyboard.isDown("lshift", "rshift") and 1 or 0     -- Shift+F3 = порт 2
    pads.pad_type[port] = (pads.pad_type[port] == 3) and 6 or 3
  elseif scancode == "f5" and rom_info then reset_machine()
  elseif scancode == "f6" then audio.cycle_quality()
  elseif scancode == "f7" then frameskip = (frameskip + 1) % 4
  elseif scancode == "f8" then profiling = not profiling; ffi.fill(prof, 32, 0); prof_frames = 0 end
end

function love.keyreleased(key, scancode)
  input.keyreleased(scancode)
end

function love.joystickadded(j) input.joystickadded(j) end
function love.joystickremoved(j) input.joystickremoved(j) end

function love.quit()
  save_sram()
end
