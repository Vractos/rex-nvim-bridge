-- lua/rex-bridge/form.lua: every row of the form table, the payload start rule, fence
-- length, ref styles, paths, and the capture/flush (a modified buffer is written
-- before it is referenced) on real buffers and files.

local h = dofile("tests/helpers.lua")
local form = require("rex-bridge.form")

local CTX = { cwd = "/work/shop", home = "/home/me", ref_style = "at_range" }

---A capture for the pure rules (no buffer).
---@param o table|nil
---@return RexBridgeCapture
local function cap(o)
  local c = {
    kind = "selection",
    vmode = "V",
    force_text = false,
    buf = 0,
    is_file = true,
    path = "/work/shop/src/auth/session.ts",
    label = "[session.ts]",
    l1 = 41,
    l2 = 45,
    line_count = 100,
    lines = { "a", "b", "c", "d", "e" },
    filetype = "typescript",
    modified = false,
    disk = "same",
  }
  for k, v in pairs(o or {}) do
    c[k] = v
  end
  return c
end

---@param c RexBridgeCapture
---@param ctx? RexBridgeRenderCtx
---@return string
local function payload(c, ctx)
  local text = assert(form.render(c, form.rule(c), ctx or CTX))
  return text
end

describe("form rules (first match wins)", function()
  it("<leader>at on anything: snippet", function()
    local c = cap({ force_text = true })
    assert.are.equal("snippet", form.rule(c).form)
    assert.are.equal("src/auth/session.ts:41-45\n```typescript\na\nb\nc\nd\ne\n```\n", payload(c))
    -- n <leader>at: the current line.
    local line = cap({ kind = "line", force_text = true, vmode = nil, l1 = 7, l2 = 7, lines = { "local x = 1" } })
    assert.are.equal("src/auth/session.ts:7\n```typescript\nlocal x = 1\n```\n", payload(line))
  end)

  it("linewise V of a saved, same file: ref @rel#41-45 (one line: @rel#41)", function()
    assert.are.equal("@src/auth/session.ts#41-45\n", payload(cap()))
    assert.are.equal("@src/auth/session.ts#41\n", payload(cap({ l1 = 41, l2 = 41, lines = { "a" } })))
  end)

  it("same, buffer modified: flush first, then ref; flush failed: snippet (unsaved)", function()
    local c = cap({ modified = true, disk = nil })
    assert.are.same({ form = "ref", flush = true }, form.rule(c))
    c.flush = "failed"
    c.flush_reason = "E212: Can't open file for writing"
    local r = form.rule(c)
    assert.are.equal("snippet", r.form)
    assert.are.equal(form.PREFIX_UNSAVED, r.prefix)
    assert.matches("^%(unsaved%) src/auth/session.ts:41%-45\n```typescript\n", payload(c))
    -- The write declined because the disk changed (flush keeps the buffer modified):
    -- (unsaved, file changed on disk) + notify. A real buffer runs this below.
    c.flush_reason = "conflict"
    r = form.rule(c)
    assert.are.equal(form.PREFIX_UNSAVED_CONFLICT, r.prefix)
    assert.is_not_nil(r.notify)
  end)

  it("same, not modified but the disk differs: snippet (as shown in Neovim; file changed on disk) + notify", function()
    for _, disk in ipairs({ "changed", "deleted" }) do
      local c = cap({ disk = disk })
      local r = form.rule(c)
      assert.are.equal("snippet", r.form)
      assert.is_not_nil(r.notify)
      assert.matches("^%(as shown in Neovim; file changed on disk%) src/auth/session.ts:41%-45\n", payload(c))
    end
  end)

  it("selection covering 1..$ of a saved, same file: file ref @rel", function()
    assert.are.equal("@src/auth/session.ts\n", payload(cap({ l1 = 1, l2 = 100 })))
    -- Charwise of every character (ggvG$): the same file ref.
    local all = cap({ vmode = "v", l1 = 1, l2 = 100, covers_all = true })
    assert.are.equal("@src/auth/session.ts\n", payload(all))
    -- Not when modified or the disk differs: exact text.
    assert.are.equal(
      "snippet",
      form.rule(cap({ vmode = "v", l1 = 1, l2 = 100, covers_all = true, modified = true })).form
    )
    assert.are.equal(
      "snippet",
      form.rule(cap({ vmode = "v", l1 = 1, l2 = 100, covers_all = true, disk = "changed" })).form
    )
    -- 1..$ charwise but not every character: snippet.
    assert.are.equal("snippet", form.rule(cap({ vmode = "v", l1 = 1, l2 = 100, covers_all = false })).form)
  end)

  it("normal <leader>aa on a saved, same file: file ref; modified: flush first; not a file: error", function()
    local c = cap({ kind = "file", vmode = nil })
    assert.are.equal("@src/auth/session.ts\n", payload(c))
    assert.are.same(
      { form = "file_ref", flush = true },
      form.rule(cap({ kind = "file", vmode = nil, modified = true }))
    )
    local failed =
      form.rule(cap({ kind = "file", vmode = nil, modified = true, flush = "failed", flush_reason = "E45" }))
    assert.are.equal("error", failed.form)
    assert.matches("nothing sent", failed.msg)
    assert.are.equal("error", form.rule(cap({ kind = "file", vmode = nil, is_file = false })).form)
    local changed = form.rule(cap({ kind = "file", vmode = nil, disk = "changed" }))
    assert.are.equal("file_ref", changed.form)
    assert.is_not_nil(changed.notify)
    assert.are.equal("error", form.rule(cap({ kind = "file", vmode = nil, disk = "deleted" })).form)
  end)

  it("charwise, one line, ≤ 120 chars, no backtick: inline path:41 `text`", function()
    local c = cap({ vmode = "v", l1 = 41, l2 = 41, lines = { "validateToken(req)" } })
    assert.are.equal("inline", form.rule(c).form)
    assert.are.equal("src/auth/session.ts:41 `validateToken(req)`\n", payload(c))
  end)

  it("charwise with a backtick, over 120 chars, or on several lines: snippet", function()
    local tick = cap({ vmode = "v", l1 = 3, l2 = 3, lines = { "a `b` c" } })
    assert.are.equal("snippet", form.rule(tick).form)
    assert.are.equal("src/auth/session.ts:3\n```typescript\na `b` c\n```\n", payload(tick))
    local long = cap({ vmode = "v", l1 = 3, l2 = 3, lines = { string.rep("x", 121) } })
    assert.are.equal("snippet", form.rule(long).form)
    assert.are.equal("inline", form.rule(cap({ vmode = "v", l1 = 3, l2 = 3, lines = { string.rep("é", 120) } })).form)
    local multi = cap({ vmode = "v", l1 = 3, l2 = 4, lines = { "end of three", "start of four" } })
    assert.are.equal("snippet", form.rule(multi).form)
  end)

  it("blockwise, scratch, terminal and other buftype buffers: snippet with the buffer label", function()
    assert.are.equal("snippet", form.rule(cap({ vmode = "\22" })).form)
    local scratch = cap({ is_file = false, path = nil, label = "[No Name]", filetype = "" })
    assert.are.equal("[No Name]:41-45\n```\na\nb\nc\nd\ne\n```\n", payload(scratch))
    local term =
      cap({ is_file = false, path = nil, label = "terminal", filetype = "", lines = { "$ ls" }, l1 = 2, l2 = 2 })
    assert.are.equal("terminal:2\n```\n$ ls\n```\n", payload(term))
  end)

  it("exact text of a modified buffer is marked (unsaved)", function()
    local c = cap({ vmode = "v", l1 = 3, l2 = 3, lines = { "x" }, modified = true })
    assert.are.equal("(unsaved) src/auth/session.ts:3 `x`\n", payload(c))
  end)
end)

describe("form payload start rule", function()
  it('allows [A-Za-z0-9@._`[(] first, else prefixes "File "', function()
    for _, ok in ipairs({ "a", "Z", "0", "@x", ".x", "_x", "`x", "[x", "(x" }) do
      assert.are.equal(ok, form.start_rule(ok))
    end
    for _, bad in ipairs({ "/tmp/x", "!b.md", "#a.md", "~/x", "-x", " x" }) do
      assert.are.equal("File " .. bad, form.start_rule(bad))
    end
  end)

  it("file outside cwd but under ~, outside both (absolute), named #a.md or !b.md", function()
    local home_file =
      cap({ force_text = true, path = "/home/me/notes/x.md", filetype = "markdown", l1 = 1, l2 = 1, lines = { "hi" } })
    assert.are.equal("File ~/notes/x.md:1\n```markdown\nhi\n```\n", payload(home_file))
    assert.are.equal("@~/notes/x.md#1\n", payload(cap({ path = "/home/me/notes/x.md", l1 = 1, l2 = 1 })))
    local abs = cap({ force_text = true, path = "/etc/hosts", filetype = "", l1 = 2, l2 = 2, lines = { "127.0.0.1" } })
    assert.are.equal("File /etc/hosts:2\n```\n127.0.0.1\n```\n", payload(abs))
    assert.are.equal("@/etc/hosts#2\n", payload(cap({ path = "/etc/hosts", l1 = 2, l2 = 2 })))
    local hash =
      cap({ force_text = true, path = "/work/shop/#a.md", l1 = 1, l2 = 1, lines = { "x" }, filetype = "markdown" })
    assert.are.equal("File #a.md:1\n```markdown\nx\n```\n", payload(hash))
    local bang = cap({ vmode = "v", path = "/work/shop/!b.md", l1 = 1, l2 = 1, lines = { "x" } })
    assert.are.equal("File !b.md:1 `x`\n", payload(bang))
    assert.are.equal("@#a.md#1\n", payload(cap({ path = "/work/shop/#a.md", l1 = 1, l2 = 1 })))
  end)

  it("every payload ends with a newline", function()
    local samples = {
      cap(),
      cap({ force_text = true }),
      cap({ vmode = "v", l1 = 1, l2 = 1, lines = { "x" } }),
      cap({ kind = "file", vmode = nil }),
      cap({ is_file = false, path = nil, label = "[No Name]" }),
    }
    for i, c in ipairs(samples) do
      assert.are.equal("\n", payload(c):sub(-1), i)
    end
  end)
end)

describe("form builders", function()
  it("fence = max(3, longest backtick run + 1)", function()
    assert.are.equal("```", form.fence("no ticks"))
    assert.are.equal("```", form.fence("one ` and two ``"))
    assert.are.equal("````", form.fence("a ``` fence"))
    assert.are.equal("`````", form.fence("````"))
    local c = cap({ force_text = true, lines = { "```lua", "x", "```" }, l1 = 1, l2 = 3, filetype = "markdown" })
    assert.are.equal("src/auth/session.ts:1-3\n````markdown\n```lua\nx\n```\n````\n", payload(c))
  end)

  it("language from filetype with the small map", function()
    assert.are.equal("tsx", form.lang("typescriptreact"))
    assert.are.equal("jsx", form.lang("javascriptreact"))
    assert.are.equal("bash", form.lang("sh"))
    assert.are.equal("lua", form.lang("lua"))
    assert.are.equal("", form.lang(""))
    assert.are.equal("", form.lang(nil))
  end)

  it("ref styles: at_range, at_file_plus_lines, plain", function()
    assert.are.equal("@p.ts#41-45\n", form.ref("p.ts", 41, 45, "at_range"))
    assert.are.equal("@p.ts (lines 41-45)\n", form.ref("p.ts", 41, 45, "at_file_plus_lines"))
    assert.are.equal("@p.ts (line 41)\n", form.ref("p.ts", 41, 41, "at_file_plus_lines"))
    assert.are.equal("p.ts:41-45\n", form.ref("p.ts", 41, 45, "plain"))
    assert.are.equal("p.ts\n", form.ref("p.ts", nil, nil, "plain"))
    assert.are.equal("@p.ts\n", form.ref("p.ts", nil, nil, "at_file_plus_lines"))
    local plain_ctx = { cwd = CTX.cwd, home = CTX.home, ref_style = "plain" }
    assert.are.equal("File /etc/hosts:2\n", payload(cap({ path = "/etc/hosts", l1 = 2, l2 = 2 }), plain_ctx))
  end)

  it("a path with whitespace is never an @-mention (plain form)", function()
    assert.are.equal("my dir/a.ts:3-4\n", form.ref("my dir/a.ts", 3, 4, "at_range"))
    assert.are.equal("my dir/a.ts\n", form.ref("my dir/a.ts", nil, nil, "at_range"))
  end)

  it("display_path: relative to cwd, ~ under HOME, else absolute", function()
    assert.are.equal("src/a.ts", form.display_path("/work/shop/src/a.ts", "/work/shop", "/home/me"))
    assert.are.equal("~/x/a.ts", form.display_path("/home/me/x/a.ts", "/work/shop", "/home/me"))
    assert.are.equal("/work/shopping/a.ts", form.display_path("/work/shopping/a.ts", "/work/shop", "/home/me"))
    assert.are.equal("~/shop/a.ts", form.display_path("/home/me/shop/a.ts", "", "/home/me"))
    assert.are.equal("/opt/a.ts", form.display_path("/opt/a.ts", "", ""))
  end)

  it("too_big: over 1,500 lines or 200 KB", function()
    assert.is_false(form.too_big(string.rep("x\n", 1500)))
    assert.is_true(form.too_big(string.rep("x\n", 1501)))
    assert.is_true(form.too_big(string.rep("x", 200 * 1024 + 1)))
  end)

  it("summary: the first line, cut at 60 characters", function()
    assert.are.equal("@a.ts#1", form.summary("@a.ts#1\n"))
    assert.are.equal(60, vim.fn.strchars(form.summary(string.rep("y", 100) .. "\n")))
  end)
end)

describe("form capture, disk state and flush (real buffers)", function()
  local dir

  before_each(function()
    dir = vim.uv.fs_realpath(h.scratch_dir("form"))
  end)

  after_each(function()
    pcall(vim.keymap.del, "x", "<F12>")
    vim.cmd("silent! %bwipeout!")
  end)

  ---Open a file with these lines (written to disk first).
  ---@param name string
  ---@param lines string[]
  ---@return integer buf
  local function open(name, lines)
    local path = dir .. "/" .. name
    h.write(path, table.concat(lines, "\n") .. "\n")
    vim.cmd.edit(vim.fn.fnameescape(path))
    return vim.api.nvim_get_current_buf()
  end

  ---Run keys that end with <F12>, which captures the selection like the real key.
  ---@param keys string  e.g. "2GVj"
  ---@param force_text boolean|nil
  ---@return RexBridgeCapture|nil, string|nil
  local function select_and_capture(keys, force_text)
    local got, err = nil, nil
    vim.keymap.set("x", "<F12>", function()
      got, err = form.capture_selection(force_text == true)
    end)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys .. "<F12>", true, false, true), "x", false)
    return got, err
  end

  it("capture of a linewise selection: lines, range, path, saved and same on disk; Visual mode ends", function()
    local buf = open("a.lua", { "one", "two", "three", "four" })
    local c = assert(select_and_capture("2GVj"))
    assert.are.equal("n", vim.api.nvim_get_mode().mode)
    assert.are.equal("V", c.vmode)
    assert.are.equal(2, c.l1)
    assert.are.equal(3, c.l2)
    assert.are.same({ "two", "three" }, c.lines)
    assert.are.equal(dir .. "/a.lua", c.path)
    assert.are.equal("lua", c.filetype)
    assert.is_false(c.modified)
    assert.are.equal("same", c.disk)
    assert.are.equal(buf, c.buf)
    local rule = form.decide(c)
    assert.are.equal("ref", rule.form)
    assert.are.equal("@a.lua#2-3\n", form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" }))
  end)

  it("capture of a charwise selection inside one line: inline", function()
    open("b.lua", { "local value = compute(x)" })
    local c = assert(select_and_capture("1G0wwwviw"))
    assert.are.equal("v", c.vmode)
    assert.are.same({ "compute" }, c.lines)
    local rule = form.decide(c)
    assert.are.equal("b.lua:1 `compute`\n", form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" }))
  end)

  it("capture of v$ (past the end of the line) on one line: still inline, no extra empty line", function()
    open("b2.lua", { "local value = compute(x)", "next" })
    local c = assert(select_and_capture("1G0wwwv$"))
    assert.are.equal(1, #c.lines)
    assert.are.equal("compute(x)", c.lines[1])
    assert.are.equal("inline", form.decide(c).form)
  end)

  it("capture of a blockwise selection: snippet of the block", function()
    open("c.txt", { "abcd", "efgh" })
    local c = assert(select_and_capture("1G0l<C-v>jl"))
    assert.are.equal("\22", c.vmode)
    assert.are.same({ "bc", "fg" }, c.lines)
    assert.are.equal("snippet", form.decide(c).form)
  end)

  it("a modified buffer sent as a ref is written first, then referenced", function()
    local buf = open("d.lua", { "one", "two", "three" })
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "TWO" })
    assert.is_true(vim.bo[buf].modified)
    local c = assert(select_and_capture("2GV"))
    assert.is_true(c.modified)
    local rule = form.decide(c)
    assert.are.equal("ref", rule.form)
    assert.is_false(vim.bo[buf].modified)
    assert.are.equal("one\nTWO\nthree\n", h.read(dir .. "/d.lua"))
    assert.are.equal("ok", c.flush)
  end)

  it("when the write fails, the selection goes as exact text marked (unsaved), with a notify", function()
    local sub = dir .. "/gone"
    assert(vim.fn.mkdir(sub, "p") == 1)
    h.write(sub .. "/e.lua", "one\ntwo\n")
    vim.cmd.edit(vim.fn.fnameescape(sub .. "/e.lua"))
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "ONE" })
    vim.fn.delete(sub, "rf") -- the write cannot create the file now
    local c = assert(select_and_capture("1GV"))
    local notes, restore = h.capture_notify()
    local rule = form.decide(c)
    restore()
    assert.are.equal("snippet", rule.form)
    assert.are.equal(form.PREFIX_UNSAVED, rule.prefix)
    assert.are.equal("failed", c.flush)
    assert.is_true(vim.bo[buf].modified)
    assert.are.equal(1, #notes)
    assert.matches("could not write e.lua", notes[1].msg)
    local text = form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" })
    assert.are.equal("(unsaved) gone/e.lua:1\n```lua\nONE\n```\n", text)
  end)

  it("not modified but the file changed on disk: disk_state changed, snippet as shown in Neovim", function()
    local buf = open("f.lua", { "one", "two" })
    h.write(dir .. "/f.lua", "one\nclaude edited\n")
    assert.are.equal("changed", form.disk_state(buf))
    local c = assert(select_and_capture("1GVj"))
    local rule = form.decide(c)
    assert.are.equal("snippet", rule.form)
    assert.are.equal(form.PREFIX_DISK_CHANGED, rule.prefix)
    os.remove(dir .. "/f.lua")
    assert.are.equal("deleted", form.disk_state(buf))
  end)

  it("disk_state: same for a file without a final EOL and for dos line ends", function()
    h.write(dir .. "/g.txt", "a\nb")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/g.txt"))
    assert.are.equal("same", form.disk_state(vim.api.nvim_get_current_buf()))
    h.write(dir .. "/h.txt", "a\r\nb\r\n")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/h.txt"))
    assert.are.equal("dos", vim.bo.fileformat)
    assert.are.equal("same", form.disk_state(vim.api.nvim_get_current_buf()))
  end)

  -- Gotcha (Neovim 0.10): this spec answers the "changed since reading it" prompt of
  -- :write with typeahead. Headless 0.10 does not read typeahead for that prompt and
  -- blocks, and plenary then drops the whole file without reporting it. Users always
  -- have a UI there, so only this headless spec is skipped on 0.10.
  local it_answers_write_prompt = vim.fn.has("nvim-0.11") == 1 and it or pending

  it_answers_write_prompt(
    "write conflict: modified buffer, the file changed on disk, the write declined (n): (unsaved, file changed on disk) + notice",
    function()
      local buf = open("k.lua", { "one", "two", "three" })
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "TWO" })
      h.write(dir .. "/k.lua", "one\nclaude\nthree\nfour\n")
      local later = os.time() + 10 -- the mtime Neovim read must differ
      assert(vim.uv.fs_utime(dir .. "/k.lua", later, later))
      local c = assert(select_and_capture("2GV"))
      local notes, restore = h.capture_notify()
      vim.api.nvim_feedkeys("n", "t", false) -- answers Neovim's "changed since reading it" prompt
      local ok, rule = pcall(form.decide, c)
      restore()
      assert(ok, rule)
      assert.are.equal("conflict", c.flush_reason)
      assert.is_true(vim.bo[buf].modified)
      assert.are.equal("one\nclaude\nthree\nfour\n", h.read(dir .. "/k.lua")) -- Claude's version kept
      assert.are.equal("snippet", rule.form)
      assert.are.equal(form.PREFIX_UNSAVED_CONFLICT, rule.prefix)
      assert.matches("changed on disk", rule.notify)
      assert.are.equal(0, #notes) -- send.submit_capture shows rule.notify; decide adds no "could not write"
      local text = form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" })
      assert.are.equal("(unsaved, file changed on disk) k.lua:2\n```lua\nTWO\n```\n", text)
      -- n <leader>aa on the same buffer: an error that says why, nothing sent.
      vim.api.nvim_feedkeys("n", "t", false)
      local file_rule = form.decide(form.capture_normal("file"))
      assert.are.equal("error", file_rule.form)
      assert.matches("write was declined", file_rule.msg)
    end
  )

  it("flush: a plain write is not a reflow (the tick moves, the text does not)", function()
    local buf = open("m.lua", { "one", "two" })
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "ONE" })
    local tick = vim.api.nvim_buf_get_changedtick(buf)
    local ok, reason, reflowed = form.flush(buf)
    assert.is_true(ok, reason)
    assert.is_false(reflowed)
    assert.is_true(vim.api.nvim_buf_get_changedtick(buf) > tick) -- why the tick is not used
  end)

  it(
    "flush: a BufWritePre formatter that changes lines is a reflow; the selection is rebuilt from the marks",
    function()
      local buf = open("n.lua", { "a", "b", "c", "d" })
      vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "B" })
      local group = vim.api.nvim_create_augroup("FormSpecReflow", { clear = true })
      vim.api.nvim_create_autocmd("BufWritePre", {
        group = group,
        buffer = buf,
        callback = function()
          vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- header added by a formatter" })
        end,
      })
      local c = assert(select_and_capture("2GVj"))
      assert.are.same({ "B", "c" }, c.lines)
      local rule = form.decide(c)
      vim.api.nvim_del_augroup_by_id(group)
      assert.are.equal("ok", c.flush)
      assert.are.equal("ref", rule.form)
      assert.are.equal(3, c.l1)
      assert.are.equal(4, c.l2)
      assert.are.same({ "B", "c" }, c.lines)
      assert.are.equal(5, c.line_count)
      assert.are.equal("@n.lua#3-4\n", form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" }))
    end
  )

  it("charwise selection of the whole saved file (ggvG$): file ref", function()
    open("o.lua", { "first", "second", "third" })
    local c = assert(select_and_capture("gg0vG$"))
    assert.is_true(c.covers_all)
    local rule = form.decide(c)
    assert.are.equal("file_ref", rule.form)
    assert.are.equal("@o.lua\n", form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" }))
    -- Missing the first character: not the whole file.
    local part = assert(select_and_capture("gg0lvG$"))
    assert.is_false(part.covers_all)
    assert.are.equal("snippet", form.decide(part).form)
  end)

  it("normal-mode captures: the file (aa) and the current line (at)", function()
    open("i.lua", { "first", "second" })
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    local file = form.capture_normal("file")
    assert.are.equal("file_ref", form.decide(file).form)
    assert.are.equal("@i.lua\n", form.render(file, form.decide(file), { cwd = dir, home = "", ref_style = "at_range" }))
    local line = form.capture_normal("line")
    local rule = form.decide(line)
    assert.are.equal(
      "i.lua:2\n```lua\nsecond\n```\n",
      form.render(line, rule, { cwd = dir, home = "", ref_style = "at_range" })
    )
  end)

  it("a scratch buffer: not a file; n <leader>aa explains, a selection is a snippet", function()
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "scratch text" })
    local file = form.capture_normal("file")
    assert.is_false(file.is_file)
    assert.are.equal("error", form.decide(file).form)
    local c = assert(select_and_capture("1GV"))
    local rule = form.decide(c)
    assert.are.equal(
      "[No Name]:1\n```\nscratch text\n```\n",
      form.render(c, rule, { cwd = dir, home = "", ref_style = "at_range" })
    )
  end)
end)
