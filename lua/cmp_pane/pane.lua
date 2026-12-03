local backend = require "cmp_pane.backend"
local config = require "cmp_pane.config"

---@param msg string
local function log(msg)
  local ok, debug = pcall(require, "cmp.utils.debug")
  if ok then
    debug.log(msg)
  end
end

---@class CmpPaneGatherer
---@field backend CmpPaneBackend
---@field current string? 自分のペイン id
---@field callback fun(result?: table<string, CmpPanePane>): nil
---@field word string
---@field cancelled boolean
---@field _handles vim.SystemObj[]
local Pane = {}

---@param word string
---@param callback fun(result?: table<string, CmpPanePane>): nil
---@return CmpPaneGatherer
Pane.new = function(word, callback)
  local b = backend.detect()
  return setmetatable({
    backend = b,
    -- 環境変数はここ (メインコンテキスト) で拾う。vim.system の on_exit は
    -- fast event context で、vim.env を触ると E5560 になる。
    current = b and b.current() or nil,
    word = word:lower(),
    callback = callback,
    cancelled = false,
    _handles = {},
  }, { __index = Pane })
end

---@return nil
function Pane:cancel()
  self.cancelled = true
  ---@param handle vim.SystemObj
  vim.iter(self._handles):each(function(handle)
    pcall(function()
      handle:kill(15)
    end)
  end)
  self._handles = {}
end

---@private
---@return string
function Pane:executable()
  return config.executable or self.backend.executable
end

---@return nil
function Pane:gather()
  if self.cancelled or not self.backend then
    return self.callback()
  end
  self:system(self.backend.list_cmd(self:executable()), function(result)
    if self.cancelled then
      return
    end
    local pane_list = self.backend.parse(result, self.current)
    if not pane_list then
      return self.callback()
    end
    local panes = vim
      .iter(pane_list.panes)
      ---@param pane CmpPanePane
      :filter(function(pane)
        return (config.all_windows or pane.win == pane_list.current.win)
          and (config.all_tabs or pane.tab == pane_list.current.tab)
      end)
      :totable()
    self:fetch_panes(panes)
  end)
end

-- Windows には sh が無い。fast event context では vim.fn.has() を呼べない
-- ので、読み込んだときに調べておく。
local is_windows = vim.uv.os_uname().sysname:find "Windows" ~= nil

-- ペインごとにプロセスを起動して内容を取る。sh の無い Windows で使う。
---@private
---@param panes CmpPanePane[]
---@return nil
function Pane:fetch_each(panes)
  if self.cancelled then
    return self.callback()
  end
  if #panes == 0 then
    return self.callback()
  end
  local count = 0
  ---@type table<string, CmpPanePane>
  local word_map = {}
  ---@param pane CmpPanePane
  vim.iter(panes):each(function(pane)
    self:system(self.backend.text_cmd(self:executable(), pane.id), function(content)
      if self.cancelled then
        return
      end
      self:parse_pane(pane, word_map, content)
      count = count + 1
      if count == #panes then
        self.callback(word_map)
      end
    end)
  end)
end

-- シェルの引数として渡せるよう ' で囲む。vim.fn.shellescape は fast event
-- context (vim.system の on_exit) では呼べないので自前で行う。
---@param s string
---@return string
local function quote(s)
  return "'" .. s:gsub("'", [['\'']]) .. "'"
end

---@private
---@param panes CmpPanePane[]
---@return nil
function Pane:fetch_panes(panes)
  if self.cancelled then
    return self.callback()
  end
  if #panes == 0 then
    return self.callback()
  end
  if is_windows then
    return self:fetch_each(panes)
  end
  -- ペインごとに vim.system でプロセスを起動すると、macOS では起動のたびに
  -- メインループが数ミリ秒止まる。kitty のウィンドウが 30 個あれば 200 ミリ秒
  -- 近く止まり、そのあいだは入力も描画も待たされる。そこでシェルを 1 つだけ
  -- 起動し、その中で各ペインの内容を並列に取って、ペインごとのファイルに書か
  -- せる。
  local dir = vim.uv.fs_mkdtemp(vim.fs.joinpath(vim.uv.os_tmpdir(), "cmp-pane.XXXXXX"))
  if not dir then
    return self.callback()
  end
  local exe = self:executable()
  local lines = vim
    .iter(ipairs(panes))
    ---@param i integer
    ---@param pane CmpPanePane
    :map(function(i, pane)
      local cmd = vim.iter(self.backend.text_cmd(exe, pane.id)):map(quote):join " "
      return ("%s > %s 2>/dev/null &"):format(cmd, quote(vim.fs.joinpath(dir, tostring(i))))
    end)
    :totable()
  table.insert(lines, "wait")
  local ok, err = pcall(vim.system, { "sh", "-c", table.concat(lines, "\n") }, {}, function()
    -- 打ち切られていても一時ディレクトリは片付ける。シェルは止めずに終わる
    -- のを待つ (止めても中で起動したプロセスは残り、ファイルを書き続ける)。
    local word_map = {}
    for i, pane in ipairs(panes) do
      local path = vim.fs.joinpath(dir, tostring(i))
      local f = io.open(path)
      if f then
        local content = f:read "*a"
        f:close()
        if not self.cancelled then
          self:parse_pane(pane, word_map, content)
        end
      end
      os.remove(path)
    end
    vim.uv.fs_rmdir(dir)
    if not self.cancelled then
      self.callback(word_map)
    end
  end)
  if not ok then
    log(("[cmp_pane] failed to spawn: %s"):format(err))
    vim.uv.fs_rmdir(dir)
    self.callback()
  end
end

---@private
---@param pane CmpPanePane
---@param word_map table<string, CmpPanePane>
---@param content string
---@return nil
function Pane:parse_pane(pane, word_map, content)
  ---@param word string
  vim.iter(content:gmatch "[%w%d_:/.%-~]+"):each(function(word)
    if not word:lower():match(self.word) then
      return
    end
    local cleaned = word:gsub("[:.]+$", "")
    if #cleaned == 0 then
      return
    end
    word_map[cleaned] = pane
    ---@param w string
    vim.iter(word:gmatch "[%w%d]+"):each(function(w)
      word_map[w] = pane
    end)
  end)
end

---@private
---@param cmd string[]
---@param cb fun(result: string): nil
function Pane:system(cmd, cb)
  local handle
  local ok, err = pcall(function()
    handle = vim.system(cmd, { text = true }, function(obj)
      if self.cancelled then
        return
      end
      if obj.code == 0 then
        cb(obj.stdout)
      else
        log(("[cmp_pane] code: %d, stderr: %s"):format(obj.code, obj.stderr))
        self.callback()
      end
    end)
  end)
  if ok and handle then
    table.insert(self._handles, handle)
  end
  if not ok then
    log(("[cmp_pane] failed to spawn: %s"):format(err))
    self.callback()
  end
end

return {
  ---@return boolean
  is_available = function()
    return backend.detect() ~= nil
  end,

  ---@param word string
  ---@param callback fun(words?: table<string, CmpPanePane>): nil
  ---@return fun(): nil cancel
  start = function(word, callback)
    local p = Pane.new(word, callback)
    p:gather()
    return function()
      p:cancel()
    end
  end,
}
