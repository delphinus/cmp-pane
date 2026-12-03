local backend = require "cmp_pane.backend"
local config = require "cmp_pane.config"

---@param msg string
local function log(msg)
  local ok, debug = pcall(require, "cmp.utils.debug")
  if ok then
    debug.log(msg)
  end
end

-- Windows には sh が無い。fast event context では vim.fn.has() を呼べない
-- ので、読み込んだときに調べておく。
local is_windows = vim.uv.os_uname().sysname:find "Windows" ~= nil

---@class CmpPaneContent
---@field pane CmpPanePane
---@field text string 表示内容

-- 取ったペインの内容。補完のソースは 1 文字打つごとに聞き直され、内容を取る
-- には数百ミリ秒かかるので、取り終わる前に次の文字が来ることが多い。そのたび
-- に取り直すと、端末のコマンドがペインの数だけ何度も起動して重くなる。取った
-- 内容は短いあいだ使い回し、取っている途中なら、その結果を待って使う。
local cache_ms = 2000
---@type { contents?: CmpPaneContent[], at: integer, waiters?: (fun(contents?: CmpPaneContent[]): nil)[] }
local cache = { at = 0 }

-- コマンドを起動し、成功したら標準出力を、失敗したら nil を cb に渡す。cb は
-- fast event context で呼ばれる。
---@param cmd string[]
---@param cb fun(stdout?: string): nil
local function run(cmd, cb)
  local ok, err = pcall(vim.system, cmd, { text = true }, function(obj)
    if obj.code == 0 then
      cb(obj.stdout)
    else
      log(("[cmp_pane] code: %d, stderr: %s"):format(obj.code, obj.stderr))
      cb()
    end
  end)
  if not ok then
    log(("[cmp_pane] failed to spawn: %s"):format(err))
    cb()
  end
end

-- シェルの引数として渡せるよう ' で囲む。vim.fn.shellescape は fast event
-- context (vim.system の on_exit) では呼べないので自前で行う。
---@param s string
---@return string
local function quote(s)
  return "'" .. s:gsub("'", [['\'']]) .. "'"
end

-- ペインごとにプロセスを起動して内容を取る。sh の無い Windows で使う。
---@param b CmpPaneBackend
---@param exe string
---@param panes CmpPanePane[]
---@param cb fun(contents: CmpPaneContent[]): nil
local function fetch_each(b, exe, panes, cb)
  ---@type (CmpPaneContent|false)[]
  local got = {}
  local count = 0
  for i, pane in ipairs(panes) do
    run(b.text_cmd(exe, pane.id), function(text)
      got[i] = text and { pane = pane, text = text } or false
      count = count + 1
      if count == #panes then
        cb(vim
          .iter(got)
          :filter(function(c)
            return c ~= false
          end)
          :totable())
      end
    end)
  end
end

-- ペインごとに vim.system でプロセスを起動すると、macOS では起動のたびに
-- メインループが数ミリ秒止まる。kitty のウィンドウが 30 個あれば 200 ミリ秒
-- 以上止まり、そのあいだは入力も描画も待たされる。そこでシェルを 1 つだけ
-- 起動し、その中で各ペインの内容を並列に取って、ペインごとのファイルに書か
-- せる。
---@param b CmpPaneBackend
---@param exe string
---@param panes CmpPanePane[]
---@param cb fun(contents?: CmpPaneContent[]): nil
local function fetch_in_shell(b, exe, panes, cb)
  local dir = vim.uv.fs_mkdtemp(vim.fs.joinpath(vim.uv.os_tmpdir(), "cmp-pane.XXXXXX"))
  if not dir then
    return cb()
  end
  local lines = vim
    .iter(ipairs(panes))
    ---@param i integer
    ---@param pane CmpPanePane
    :map(function(i, pane)
      local cmd = vim.iter(b.text_cmd(exe, pane.id)):map(quote):join " "
      return ("%s > %s 2>/dev/null &"):format(cmd, quote(vim.fs.joinpath(dir, tostring(i))))
    end)
    :totable()
  table.insert(lines, "wait")
  run({ "sh", "-c", table.concat(lines, "\n") }, function()
    ---@type CmpPaneContent[]
    local contents = {}
    for i, pane in ipairs(panes) do
      local path = vim.fs.joinpath(dir, tostring(i))
      local f = io.open(path)
      if f then
        table.insert(contents, { pane = pane, text = f:read "*a" })
        f:close()
      end
      os.remove(path)
    end
    vim.uv.fs_rmdir(dir)
    cb(contents)
  end)
end

-- ペインの一覧を取り、自分以外のペインの内容を取る。
---@param b CmpPaneBackend
---@param current string? 自分のペイン id
---@param cb fun(contents?: CmpPaneContent[]): nil
local function fetch(b, current, cb)
  local exe = config.executable or b.executable
  run(b.list_cmd(exe), function(stdout)
    local pane_list = stdout and b.parse(stdout, current)
    if not pane_list then
      return cb()
    end
    local panes = vim
      .iter(pane_list.panes)
      ---@param pane CmpPanePane
      :filter(function(pane)
        return (config.all_windows or pane.win == pane_list.current.win)
          and (config.all_tabs or pane.tab == pane_list.current.tab)
      end)
      :totable()
    if #panes == 0 then
      return cb {}
    end
    if is_windows then
      fetch_each(b, exe, panes, cb)
    else
      fetch_in_shell(b, exe, panes, cb)
    end
  end)
end

-- ペインの内容を cb に渡す。使い回せるものがあればそれを、取っている途中なら
-- その結果を渡す。
---@param b CmpPaneBackend
---@param current string?
---@param cb fun(contents?: CmpPaneContent[]): nil
local function contents_of(b, current, cb)
  if cache.contents and vim.uv.now() - cache.at < cache_ms then
    return cb(cache.contents)
  end
  if cache.waiters then
    table.insert(cache.waiters, cb)
    return
  end
  cache.waiters = { cb }
  fetch(b, current, function(contents)
    local waiters = cache.waiters or {}
    cache.waiters = nil
    if contents then
      cache.contents, cache.at = contents, vim.uv.now()
    end
    for _, w in ipairs(waiters) do
      w(contents)
    end
  end)
end

-- 内容から、打った語 (小文字) を含む語を集める。
---@param contents CmpPaneContent[]
---@param word string
---@return table<string, CmpPanePane>
local function words_of(contents, word)
  ---@type table<string, CmpPanePane>
  local word_map = {}
  for _, c in ipairs(contents) do
    for w in c.text:gmatch "[%w%d_:/.%-~]+" do
      if w:lower():find(word, 1, true) then
        local cleaned = w:gsub("[:.]+$", "")
        if #cleaned > 0 then
          word_map[cleaned] = c.pane
          for part in w:gmatch "[%w%d]+" do
            word_map[part] = c.pane
          end
        end
      end
    end
  end
  return word_map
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
    local b = backend.detect()
    if not b then
      callback()
      return function() end
    end
    local cancelled = false
    word = word:lower()
    -- 環境変数はここ (メインコンテキスト) で拾う。vim.system の on_exit は
    -- fast event context で、vim.env を触ると E5560 になる。
    contents_of(b, b.current(), function(contents)
      if cancelled then
        return
      end
      if not contents then
        return callback()
      end
      callback(words_of(contents, word))
    end)
    -- 打ち切られても内容は取り続ける。次の要求がその結果を使う。
    return function()
      cancelled = true
    end
  end,
}
