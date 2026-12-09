-- input.lua: клавиатура (2 игрока) + геймпады (до 2, горячее подключение) + экран переназначения клавиш (F4)
--
-- Клавиатура: раскладка хранится в виде «действие → scancode», сохраняется в controls.lua в папке LÖVE.
-- Геймпад: любой джойстик с SDL-маппингом (Xbox, PlayStation, Switch Pro, 8BitDo и т.п.); джойстики без маппинга
-- работают в запасном режиме: hat/оси 1-2 как крестовина, кнопки 1-8 как A B C X Y Z Mode Start.
-- Первый подключённый геймпад = игрок 1, второй = игрок 2 (клавиатура игрока 1 работает всегда параллельно).
local bit = require("bit")
local pads = require("ioports")
local band, bor, bnot = bit.band, bit.bor, bit.bnot

local input = {}
input.menu_open = false

local ACTIONS = { "up", "down", "left", "right", "a", "b", "c", "x", "y", "z", "mode", "start" }
local LABEL = {
  up = "Up", down = "Down", left = "Left", right = "Right",
  a = "A", b = "B", c = "C", x = "X", y = "Y", z = "Z", mode = "Mode", start = "Start",
}
local MASK = {
  up = pads.UP, down = pads.DOWN, left = pads.LEFT, right = pads.RIGHT,
  a = pads.A, b = pads.B, c = pads.C, x = pads.X, y = pads.Y, z = pads.Z,
  mode = pads.MODE, start = pads.START,
}

local DEFAULT = {
  [0] = { up = "up", down = "down", left = "left", right = "right",
          a = "z", b = "x", c = "c", x = "a", y = "s", z = "d", mode = "q", start = "return" },
  [1] = { up = "i", down = "k", left = "j", right = "l",
          a = "u", b = "o", c = "p", x = "7", y = "8", z = "9", mode = "0", start = "rshift" },
}

-- Кнопки геймпада (раскладка Xbox): X→A, A→B, B→C, Y→X, LB→Y, RB→Z, Back→Mode, Start→Start
local GP_BTN  = { "x", "a", "b", "y", "leftshoulder", "rightshoulder", "back", "start" }
local GP_MASK = { pads.A, pads.B, pads.C, pads.X, pads.Y, pads.Z, pads.MODE, pads.START }
-- Запасной режим для джойстиков без маппинга: кнопки 1..8
local RAW_MASK = { pads.A, pads.B, pads.C, pads.X, pads.Y, pads.Z, pads.MODE, pads.START }
local DEADZONE = 0.5

local bind = { [0] = {}, [1] = {} }      -- bind[порт][действие] = scancode
local keyport, keymask = {}, {}          -- scancode → порт / маска
local kb = { [0] = 0, [1] = 0 }          -- удерживаемые клавиатурные маски
local joys = {}                          -- подключённые джойстики (порт = индекс-1)

local function rebuild()
  keyport, keymask = {}, {}
  for port = 0, 1 do
    for _, act in ipairs(ACTIONS) do
      local sc = bind[port][act]
      if sc then keyport[sc] = port; keymask[sc] = MASK[act] end
    end
  end
end

local function set_defaults()
  for port = 0, 1 do
    for _, act in ipairs(ACTIONS) do bind[port][act] = DEFAULT[port][act] end
  end
  rebuild()
end

local function save()
  local t = { "return {\n" }
  for port = 0, 1 do
    t[#t + 1] = string.format("  [%d] = {", port)
    for _, act in ipairs(ACTIONS) do
      t[#t + 1] = string.format(" %s = %q,", act, bind[port][act] or "")
    end
    t[#t + 1] = " },\n"
  end
  t[#t + 1] = "}\n"
  pcall(love.filesystem.write, "controls.lua", table.concat(t))
end

local function load_config()
  if not love.filesystem.getInfo("controls.lua") then return end
  local chunk = love.filesystem.load("controls.lua")
  if not chunk then return end
  local ok, cfg = pcall(chunk)
  if not ok or type(cfg) ~= "table" then return end
  for port = 0, 1 do
    local src = cfg[port]
    if type(src) == "table" then
      for _, act in ipairs(ACTIONS) do
        local v = src[act]
        if type(v) == "string" and v ~= "" then bind[port][act] = v end
      end
    end
  end
  rebuild()
end

-- ===================== геймпады =====================
local function has(j)
  for i = 1, #joys do if joys[i] == j then return true end end
  return false
end

function input.joystickadded(j)
  if #joys < 2 and not has(j) then joys[#joys + 1] = j end
end

function input.joystickremoved(j)
  for i = 1, #joys do
    if joys[i] == j then table.remove(joys, i); break end
  end
  -- если остались неназначенные джойстики — подхватываем
  for _, other in ipairs(love.joystick.getJoysticks()) do
    if #joys < 2 and not has(other) and other:isConnected() then joys[#joys + 1] = other end
  end
end

function input.gamepad_count() return #joys end

local function read_pad(j)
  local m = 0
  if j:isGamepad() then
    if j:isGamepadDown("dpup")    or j:getGamepadAxis("lefty") < -DEADZONE then m = bor(m, pads.UP) end
    if j:isGamepadDown("dpdown")  or j:getGamepadAxis("lefty") >  DEADZONE then m = bor(m, pads.DOWN) end
    if j:isGamepadDown("dpleft")  or j:getGamepadAxis("leftx") < -DEADZONE then m = bor(m, pads.LEFT) end
    if j:isGamepadDown("dpright") or j:getGamepadAxis("leftx") >  DEADZONE then m = bor(m, pads.RIGHT) end
    for k = 1, #GP_BTN do
      if j:isGamepadDown(GP_BTN[k]) then m = bor(m, GP_MASK[k]) end
    end
  else
    if j:getHatCount() > 0 then
      local h = j:getHat(1)
      if h:find("u", 1, true) then m = bor(m, pads.UP) end
      if h:find("d", 1, true) then m = bor(m, pads.DOWN) end
      if h:find("l", 1, true) then m = bor(m, pads.LEFT) end
      if h:find("r", 1, true) then m = bor(m, pads.RIGHT) end
    end
    if j:getAxisCount() >= 2 then
      local ax, ay = j:getAxis(1), j:getAxis(2)
      if ay < -DEADZONE then m = bor(m, pads.UP) elseif ay > DEADZONE then m = bor(m, pads.DOWN) end
      if ax < -DEADZONE then m = bor(m, pads.LEFT) elseif ax > DEADZONE then m = bor(m, pads.RIGHT) end
    end
    local nb = j:getButtonCount()
    if nb > 8 then nb = 8 end
    for k = 1, nb do
      if j:isDown(k) then m = bor(m, RAW_MASK[k]) end
    end
  end
  return m
end

-- Вызывается каждый кадр из love.update
function input.update()
  for port = 0, 1 do
    local m = 0
    if not input.menu_open then
      m = kb[port]
      local j = joys[port + 1]
      if j and j:isConnected() then m = bor(m, read_pad(j)) end
    end
    pads.set(port, m)
  end
end

-- ===================== меню переназначения (F4) =====================
local menu_port, menu_cur, capturing = 0, 1, false
local message = ""

local function reserved(sc)
  return sc == "escape" or sc == "f1" or sc == "f2" or sc == "f3" or sc == "f4" or sc == "f5"
end

local function open_menu()
  input.menu_open = true
  kb[0], kb[1] = 0, 0
  capturing = false
  message = ""
end

local function close_menu()
  input.menu_open = false
  capturing = false
  kb[0], kb[1] = 0, 0
  save()
end

local function menu_key(sc)
  if capturing then
    if sc == "escape" then
      capturing = false; message = "Cancelled"
    elseif reserved(sc) then
      message = "Key reserved for emulator hotkeys"
    else
      local act = ACTIONS[menu_cur]
      for port = 0, 1 do                              -- снимаем старую привязку этой клавиши
        for _, a in ipairs(ACTIONS) do
          if bind[port][a] == sc then bind[port][a] = nil end
        end
      end
      bind[menu_port][act] = sc
      rebuild()
      capturing = false
      message = "Bound " .. LABEL[act] .. " = " .. sc:upper()
    end
    return
  end
  if sc == "escape" or sc == "f4" then close_menu()
  elseif sc == "up" then menu_cur = (menu_cur - 2) % #ACTIONS + 1
  elseif sc == "down" then menu_cur = menu_cur % #ACTIONS + 1
  elseif sc == "tab" then menu_port = 1 - menu_port
  elseif sc == "return" then capturing = true; message = "Press a key for " .. LABEL[ACTIONS[menu_cur]] .. "..."
  elseif sc == "delete" or sc == "backspace" then
    set_defaults(); message = "Defaults restored"
  end
end

function input.keypressed(sc)
  if input.menu_open then menu_key(sc); return true end
  if sc == "f4" then open_menu(); return true end
  local m = keymask[sc]
  if m then
    local p = keyport[sc]
    kb[p] = bor(kb[p], m)
    return true
  end
  return false
end

function input.keyreleased(sc)
  local m = keymask[sc]
  if m then
    local p = keyport[sc]
    kb[p] = band(kb[p], bnot(m))
  end
end

function input.draw()
  if not input.menu_open then return end
  local w, h = love.graphics.getDimensions()
  love.graphics.setColor(0, 0, 0, 0.88)
  love.graphics.rectangle("fill", 0, 0, w, h)
  local x0 = math.max(20, w / 2 - 230)
  local y = 28
  love.graphics.setColor(1, 1, 0.6, 1)
  love.graphics.print(string.format("CONTROLS - Player %d (keyboard)    [Tab] switch player", menu_port + 1), x0, y)
  y = y + 30
  for i, act in ipairs(ACTIONS) do
    if i == menu_cur then
      love.graphics.setColor(0.2, 0.4, 0.9, 0.9)
      love.graphics.rectangle("fill", x0 - 8, y - 3, 460, 20)
    end
    love.graphics.setColor(1, 1, 1, 1)
    local key = bind[menu_port][act]
    love.graphics.print(LABEL[act], x0, y)
    love.graphics.print((capturing and i == menu_cur) and "..." or (key and key:upper() or "-"), x0 + 160, y)
    y = y + 22
  end
  y = y + 10
  love.graphics.setColor(0.8, 0.8, 0.8, 1)
  love.graphics.print("[Up/Down] select   [Enter] rebind   [Del] defaults   [Esc/F4] save & close", x0, y)
  y = y + 24
  love.graphics.setColor(1, 0.8, 0.4, 1)
  love.graphics.print(message, x0, y)
  y = y + 34
  love.graphics.setColor(0.6, 1, 0.6, 1)
  love.graphics.print("Gamepads (auto, first = Player 1, second = Player 2):", x0, y)
  y = y + 22
  love.graphics.setColor(1, 1, 1, 1)
  if #joys == 0 then
    love.graphics.print("  none connected", x0, y); y = y + 22
  else
    for i, j in ipairs(joys) do
      love.graphics.print(string.format("  Player %d: %s%s", i, j:getName(), j:isGamepad() and "" or "  (unmapped: raw buttons 1-8)"), x0, y)
      y = y + 22
    end
  end
  y = y + 6
  love.graphics.setColor(0.8, 0.8, 0.8, 1)
  love.graphics.print("Gamepad: D-pad / left stick = move, X=A, A=B, B=C, Y=X, LB=Y, RB=Z, Back=Mode, Start=Start", x0, y)
end

function input.init()
  set_defaults()
  load_config()
  for _, j in ipairs(love.joystick.getJoysticks()) do input.joystickadded(j) end
end

return input
