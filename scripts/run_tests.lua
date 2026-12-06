vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.opt.runtimepath:prepend(vim.fn.getcwd() .. "/deps/mini.nvim")

local test = require("mini.test")
test.setup()
test.run_file(assert(arg[1], "test file required"), {
  execute = { reporter = test.gen_reporter.stdout({ quit_on_finish = true }) },
})
