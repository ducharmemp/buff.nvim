local M = {}

local mac_browser = [[
ObjC.import('AppKit')
function run(ids) {
  for (const id of ids) {
    const url = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier(id)
    if (url.isNil()) continue
    const bundle = $.NSBundle.bundleWithURL(url)
    if (bundle.isNil()) continue
    const exe = bundle.executableURL
    if (!exe.isNil() && $.NSFileManager.defaultManager.isExecutableFileAtPath(exe.path)) return ObjC.unwrap(exe.path)
  }
  return ''
}
]]

function M.resolve(configured)
  if configured and configured ~= "" then return configured end
  local env = vim.env.BUFF_CHROME
  if env and env ~= "" then return env end
  for _, name in ipairs({ "chromium", "chromium-browser", "google-chrome" }) do
    local path = vim.fn.exepath(name)
    if path ~= "" then return path end
  end
  if vim.fn.has("mac") == 1 then
    local ok, result = pcall(function()
      local cmd = { "/usr/bin/osascript", "-l", "JavaScript", "-e", mac_browser, "org.chromium.Chromium", "com.google.Chrome" }
      return vim.system(cmd, { text = true }):wait(3000)
    end)
    if ok and result.code == 0 then
      local path = (result.stdout or ""):gsub("\n$", "")
      if path ~= "" and vim.fn.executable(path) == 1 then return path end
    end
  end
end

return M
