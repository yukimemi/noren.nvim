local eq = MiniTest.expect.equality
local parse = require("noren.term").parse_osc7
local win = vim.fn.has("win32") == 1

local T = MiniTest.new_set()

T["decodes percent-escaped UTF-8"] = function()
  local uri = win and "file:///C:/Users/a%20b/%E6%97%A5%E6%9C%AC" or "file:///home/a%20b/%E6%97%A5%E6%9C%AC"
  eq(parse(uri), win and "C:/Users/a b/日本" or "/home/a b/日本")
end

T["drops the host of a local URI"] = function()
  eq(parse("file://localhost/C:/tmp"), win and "C:/tmp" or "/C:/tmp")
  eq(parse("file://myhost/home/me"), win and "//myhost/home/me" or "/home/me")
end

T["rejects other schemes"] = function()
  eq(parse("https://example.com/x"), nil)
end

return T
