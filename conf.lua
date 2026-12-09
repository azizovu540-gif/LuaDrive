-- conf.lua: настройки окна LÖVE
function love.conf(t)
  t.identity = "mdemu"            -- папка сохранений (SRAM .srm)
  t.version  = "11.3"             -- нужен ImageData:getFFIPointer (11.3+)

  t.window.title     = "LuaDrive"
  t.window.width     = 960        -- 320x224 * 3
  t.window.height    = 672
  t.window.resizable = true
  t.window.vsync     = 1

  t.modules.physics = false
  t.modules.video   = false
  t.modules.thread  = false
  t.modules.touch   = false
end
