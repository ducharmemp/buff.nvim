if vim.g.loaded_buff then return end
vim.g.loaded_buff = true

vim.api.nvim_create_user_command("BuffStart", function(opts)
  require("buff").start(opts.bang and { headless = true } or {})
end, { bang = true, desc = "Start an isolated Chrome instance; ! uses headless Chrome" })

vim.api.nvim_create_user_command("BuffStop", function()
  require("buff").stop()
end, { desc = "Stop the Chrome instance owned by buff" })

vim.api.nvim_create_user_command("BuffTabs", function()
  require("buff").tabs()
end, { desc = "Open the editable browser tab list" })

vim.api.nvim_create_user_command("Buff", function(opts)
  require("buff").action(opts.args)
end, {
  nargs = 1,
  complete = function(arglead)
    return vim.tbl_filter(function(name) return name:find(arglead, 1, true) == 1 end,
      { "page", "eval", "console", "network", "refresh", "activate", "follow", "help", "next", "previous" })
  end,
  desc = "Act on the current browser buffer",
})

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("buff_lifecycle", { clear = true }),
  callback = function() require("buff").stop() end,
})
