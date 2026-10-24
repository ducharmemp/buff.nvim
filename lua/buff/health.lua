local M = {}

function M.check()
  vim.health.start("buff.nvim")
  if vim.fn.has("nvim-0.11") == 1 then
    vim.health.ok("Neovim supports the required version")
  else
    vim.health.error("Neovim 0.11 or later is required")
  end
  if vim.fn.has("unix") == 0 then
    vim.health.error("Only Linux and macOS are supported")
  elseif vim.fn.has("mac") == 1 then
    vim.health.warn("macOS runtime behavior has not been verified")
  end
  local path = require("buff").config().chrome or vim.env.BUFF_CHROME or vim.fn.exepath("chromium")
  if path == "" then path = vim.fn.exepath("chromium-browser") end
  if path == "" then path = vim.fn.exepath("google-chrome") end
  if path == "" then
    vim.health.error("Chromium or Chrome was not found; set require('buff').setup({ chrome = '/path/to/chromium' })")
  elseif vim.fn.executable(path) == 1 then
    vim.health.ok("Browser executable: " .. path)
  else
    vim.health.error("Browser executable cannot be run: " .. path)
  end
end

return M
