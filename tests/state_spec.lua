local h = dofile("tests/helpers.lua")
local state = require("rex-bridge.state")

describe("state.dir", function()
  it("uses REX_BRIDGE_STATE (tests never touch ~/.local/state)", function()
    local dir = state.dir()
    assert.are.equal(vim.env.REX_BRIDGE_STATE, dir)
    assert.is_nil(dir:find(vim.env.HOME .. "/.local/state", 1, true))
  end)

  it("falls back to $HOME/.local/state/rex-nvim-bridge when REX_BRIDGE_STATE is unset", function()
    local saved = vim.env.REX_BRIDGE_STATE
    vim.env.REX_BRIDGE_STATE = nil
    local dir, err = state.dir()
    vim.env.REX_BRIDGE_STATE = saved
    assert.is_nil(err)
    assert.are.equal(vim.env.HOME .. "/.local/state/rex-nvim-bridge", dir)
  end)

  it("joins paths under the STATE dir", function()
    assert.are.equal(vim.env.REX_BRIDGE_STATE .. "/locks/abc", state.path("locks", "abc"))
  end)
end)

describe("state.block_uuid", function()
  it("strips the block: prefix", function()
    assert.are.equal("01a2-ff", state.block_uuid("block:01a2-ff"))
  end)

  it("rejects ids that could escape the STATE dir", function()
    local uuid, err = state.block_uuid("block:../../etc")
    assert.is_nil(uuid)
    assert.are.equal("bad_name", err.code)
  end)
end)

describe("state.write_json / read_json", function()
  local dir
  before_each(function()
    dir = h.scratch_dir("json")
  end)

  ---Names in dir that look like write_atomic tmp files.
  ---@param d string
  ---@return string[]
  local function tmp_files(d)
    local found = {}
    for name in vim.fs.dir(d) do
      if name:find("%.tmp") then
        table.insert(found, name)
      end
    end
    return found
  end

  it("writes to a unique path.tmp.<pid>.<hrtime>, then renames it over path", function()
    local path = dir .. "/sub/value.json"
    local renames = {}
    local real_rename = vim.uv.fs_rename
    vim.uv.fs_rename = function(from, to)
      table.insert(renames, { from = from, to = to, tmp_content = h.read(from) })
      return real_rename(from, to)
    end
    local ok, err = state.write_json(path, { a = 1 })
    local ok2, err2 = state.write_json(path, { a = 2 })
    vim.uv.fs_rename = real_rename

    assert.is_nil(err)
    assert.is_true(ok)
    assert.is_nil(err2)
    assert.is_true(ok2)
    assert.are.equal(2, #renames)
    local prefix = vim.pesc(path .. ".tmp.") .. vim.uv.os_getpid() .. "%.%d+$"
    assert.matches("^" .. prefix, renames[1].from)
    assert.matches("^" .. prefix, renames[2].from)
    assert.are_not.equal(renames[1].from, renames[2].from)
    assert.are.equal(path, renames[1].to)
    assert.are.equal('{"a":1}', renames[1].tmp_content)
    assert.are.same({}, tmp_files(dir .. "/sub"))
    assert.are.same({ a = 2 }, state.read_json(path))
  end)

  it("opens the tmp file with exclusive create, so a symlink at that name is never followed", function()
    local path = dir .. "/value.json"
    local victim = dir .. "/victim"
    h.write(victim, "untouched")
    local real_open = vim.uv.fs_open
    local flags_seen = {}
    vim.uv.fs_open = function(p, flags, mode)
      if p:find(".tmp.", 1, true) then
        table.insert(flags_seen, flags)
        -- Plant a symlink at the exact tmp name just before the open.
        assert(vim.uv.fs_symlink(victim, p))
      end
      return real_open(p, flags, mode)
    end
    local ok, err = state.write_json(path, { v = 1 })
    vim.uv.fs_open = real_open

    assert.are.same({ "wx" }, flags_seen)
    assert.is_false(ok)
    assert.are.equal("write_failed", err.code)
    assert.matches("EEXIST", err.msg)
    assert.are.equal("untouched", h.read(victim))
    assert.is_nil(vim.uv.fs_stat(path))
  end)

  it("creates files 0600 and directories 0700", function()
    local sub = dir .. "/private/deeper"
    local path = sub .. "/value.json"
    assert.is_true(state.write_json(path, { a = 1 }))
    assert.are.equal(384, bit.band(vim.uv.fs_stat(path).mode, 511))
    assert.are.equal(448, bit.band(vim.uv.fs_stat(sub).mode, 511))
    assert.are.equal(448, bit.band(vim.uv.fs_stat(dir .. "/private").mode, 511))
  end)

  it("keeps the old file and removes the tmp file when the rename fails", function()
    local path = dir .. "/value.json"
    assert.is_true(state.write_json(path, { v = "old" }))
    local real_rename = vim.uv.fs_rename
    vim.uv.fs_rename = function()
      return nil, "EACCES: permission denied", "EACCES"
    end
    local ok, err = state.write_json(path, { v = "new" })
    vim.uv.fs_rename = real_rename

    assert.is_false(ok)
    assert.are.equal("write_failed", err.code)
    assert.matches("EACCES", err.msg)
    assert.are.same({}, tmp_files(dir))
    assert.are.same({ v = "old" }, state.read_json(path))
  end)

  it("removes the tmp file when the write fails", function()
    local path = dir .. "/value.json"
    local real_write = vim.uv.fs_write
    vim.uv.fs_write = function()
      return nil, "ENOSPC: no space left on device", "ENOSPC"
    end
    local ok, err = state.write_json(path, { v = 1 })
    vim.uv.fs_write = real_write

    assert.is_false(ok)
    assert.are.equal("write_failed", err.code)
    assert.matches("ENOSPC", err.msg)
    assert.are.same({}, tmp_files(dir))
    assert.is_nil(vim.uv.fs_stat(path))
  end)

  it("reports a value JSON cannot encode", function()
    local ok, err = state.write_json(dir .. "/f.json", { f = function() end })
    assert.is_false(ok)
    assert.are.equal("encode_failed", err.code)
  end)

  it("reports a missing file as missing", function()
    local value, err = state.read_json(dir .. "/nope.json")
    assert.is_nil(value)
    assert.are.equal("missing", err.code)
  end)

  it("reports a corrupt file as bad_json", function()
    local path = dir .. "/corrupt.json"
    h.write(path, '{"a": 1,')
    local value, err = state.read_json(path)
    assert.is_nil(value)
    assert.are.equal("bad_json", err.code)
    assert.matches("corrupt.json", err.msg)
  end)

  it("reports an empty file as bad_json", function()
    local path = dir .. "/empty.json"
    h.write(path, "")
    local value, err = state.read_json(path)
    assert.is_nil(value)
    assert.are.equal("bad_json", err.code)
  end)

  it("decodes JSON null members as nil, not vim.NIL", function()
    local path = dir .. "/null.json"
    h.write(path, '{"a":null,"b":[1]}')
    local value = state.read_json(path)
    assert.is_nil(value.a)
    assert.are.same({ 1 }, value.b)
  end)
end)

describe("state locks", function()
  local OPTS = { stale_ms = 5000 }
  local name

  before_each(function()
    name = ("lock-%d"):format(vim.uv.hrtime())
  end)

  ---@param lock_name string
  ---@param age_ms integer
  local function make_old_lock(lock_name, age_ms)
    local path = state.path("locks", lock_name)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    h.write(path, "999999:1")
    local t = (state.now_ms() - age_ms) / 1000
    assert(vim.uv.fs_utime(path, t, t))
    return path
  end

  it("acquires a free lock with fs_open wx and creates locks/<name>", function()
    local ok, err, info = state.lock_acquire(name, OPTS)
    assert.is_nil(err)
    assert.is_true(ok)
    assert.is_false(info.stale_removed)
    assert.is_not_nil(vim.uv.fs_stat(state.path("locks", name)))
    assert.is_true(state.lock_release(name))
  end)

  it("reports busy while the lock is held, and frees it on release", function()
    assert.is_true(state.lock_acquire(name, OPTS))
    local ok, err = state.lock_acquire(name, OPTS)
    assert.is_false(ok)
    assert.are.equal("busy", err.code)

    local released, release_err = state.lock_release(name)
    assert.is_nil(release_err)
    assert.is_true(released)
    assert.is_nil(vim.uv.fs_stat(state.path("locks", name)))
    assert.is_true(state.lock_acquire(name, OPTS))
    assert.is_true(state.lock_release(name))
  end)

  it("removes a lock older than stale_ms and takes it", function()
    make_old_lock(name, 6000)
    local ok, err, info = state.lock_acquire(name, OPTS)
    assert.is_nil(err)
    assert.is_true(ok)
    assert.is_true(info.stale_removed)
    assert.is_true(state.lock_release(name))
  end)

  it("does not remove a lock younger than stale_ms", function()
    local path = make_old_lock(name, 4000)
    local ok, err = state.lock_acquire(name, OPTS)
    assert.is_false(ok)
    assert.are.equal("busy", err.code)
    assert.are.equal("999999:1", h.read(path))
    vim.uv.fs_unlink(path)
  end)

  it("refuses to release a lock it does not hold", function()
    local ok, err = state.lock_release(name)
    assert.is_false(ok)
    assert.are.equal("not_owner", err.code)
  end)

  it("leaves a lock alone that another process took over", function()
    assert.is_true(state.lock_acquire(name, OPTS))
    local path = state.path("locks", name)
    h.write(path, "12345:67") -- another process removed ours as stale and took it
    local ok, err = state.lock_release(name)
    assert.is_false(ok)
    assert.are.equal("not_owner", err.code)
    assert.are.equal("12345:67", h.read(path))
    vim.uv.fs_unlink(path)
  end)

  it("reports not_owner when our stale lock was taken over and already released", function()
    assert.is_true(state.lock_acquire(name, OPTS))
    vim.uv.fs_unlink(state.path("locks", name)) -- another process took it, then released it
    local ok, err = state.lock_release(name)
    assert.is_false(ok)
    assert.are.equal("not_owner", err.code)
  end)

  it("lock_touch refreshes the mtime of a lock we own, so it never goes stale while held", function()
    assert.is_true(state.lock_acquire(name, OPTS))
    local path = state.path("locks", name)
    local t = (state.now_ms() - 6000) / 1000 -- as if the send ran for 6 s
    assert(vim.uv.fs_utime(path, t, t))
    local ok, err = state.lock_touch(name)
    assert.is_nil(err)
    assert.is_true(ok)
    -- Fresh again: another process sees it busy, not stale.
    local other_ok, other_err = state.lock_acquire(name, OPTS)
    assert.is_false(other_ok)
    assert.are.equal("busy", other_err.code)
    assert.is_true(state.lock_release(name))
  end)

  it("lock_touch reports not_owner when another process took the lock over, or it is gone", function()
    assert.is_true(state.lock_acquire(name, OPTS))
    local path = state.path("locks", name)
    h.write(path, "12345:67")
    local ok, err = state.lock_touch(name)
    assert.is_false(ok)
    assert.are.equal("not_owner", err.code)
    assert.are.equal("12345:67", h.read(path))
    vim.uv.fs_unlink(path)
    ok, err = state.lock_touch(name)
    assert.is_false(ok)
    assert.are.equal("not_owner", err.code)
    local never_ok, never_err = state.lock_touch("never-taken")
    assert.is_false(never_ok)
    assert.are.equal("not_owner", never_err.code)
    state.lock_release(name) -- forget our token
  end)

  it("uses the default stale_ms when opts is nil, whether or not a lock exists", function()
    assert.is_true(state.lock_acquire(name, nil))
    local ok, err = state.lock_acquire(name, nil)
    assert.is_false(ok)
    assert.are.equal("busy", err.code)
    assert.is_true(state.lock_release(name))
  end)

  it("rejects bad lock opts instead of raising", function()
    for _, bad in ipairs({ "x", {}, { stale_ms = -1 }, { stale_ms = math.huge } }) do
      local ok, err = state.lock_acquire(name, bad)
      assert.is_false(ok)
      assert.are.equal("bad_opts", err.code)
    end
  end)

  it("rejects lock names with a path separator", function()
    local ok, err = state.lock_acquire("../x", OPTS)
    assert.is_false(ok)
    assert.are.equal("bad_name", err.code)
  end)
end)

describe("state.cleanup_stale", function()
  local saved_state, dir

  before_each(function()
    saved_state = vim.env.REX_BRIDGE_STATE
    dir = h.scratch_dir("cleanup")
    vim.env.REX_BRIDGE_STATE = dir
  end)

  after_each(function()
    vim.env.REX_BRIDGE_STATE = saved_state
  end)

  ---@param name string
  ---@param age_days number
  ---@return string path
  local function make_file(name, age_days)
    local path = dir .. "/" .. name
    h.write(path, "x")
    local t = (state.now_ms() - age_days * 86400 * 1000) / 1000
    assert(vim.uv.fs_utime(path, t, t))
    return path
  end

  it("removes target and held files older than 14 days and keeps the rest", function()
    local old_target = make_file("target-01a2-ff.json", 20)
    local old_held = make_file("held-01a2-ff.json", 20)
    local old_claimed = make_file("held-01a2-ff.json.claimed", 20)
    local old_tmp = make_file("target-01a2-ff.json.tmp.123.456", 20)
    local new_target = make_file("target-01a2-aa.json", 3)
    local log_file = make_file("rex-bridge.log", 40)
    local rex_state = make_file("rex-state.json", 40)
    local other = make_file("target-notes.txt", 40)
    vim.fn.mkdir(dir .. "/locks", "p")
    local lock = dir .. "/locks/target-01a2-bb.json"
    h.write(lock, "x")
    local t = (state.now_ms() - 40 * 86400 * 1000) / 1000
    assert(vim.uv.fs_utime(lock, t, t))

    local removed, err = state.cleanup_stale()
    assert.is_nil(err)
    assert.are.equal(4, removed)
    for _, gone in ipairs({ old_target, old_held, old_claimed, old_tmp }) do
      assert.is_nil(vim.uv.fs_stat(gone), gone)
    end
    for _, kept in ipairs({ new_target, log_file, rex_state, other, lock }) do
      assert.is_not_nil(vim.uv.fs_stat(kept), kept)
    end
  end)

  it("honours opts.max_age_days", function()
    make_file("target-01a2-ff.json", 3)
    assert.are.equal(0, (state.cleanup_stale({ max_age_days = 5 })))
    assert.are.equal(1, (state.cleanup_stale({ max_age_days = 2 })))
  end)

  it("never follows or removes a symlink, and skips directories", function()
    local outside = h.scratch_dir("cleanup-outside") .. "/target-01a2-cc.json"
    h.write(outside, "keep")
    local t = (state.now_ms() - 40 * 86400 * 1000) / 1000
    assert(vim.uv.fs_utime(outside, t, t))
    local link = dir .. "/target-01a2-cc.json"
    assert(vim.uv.fs_symlink(outside, link))
    vim.fn.mkdir(dir .. "/held-01a2-dd.json", "p")

    local removed, err = state.cleanup_stale({ max_age_days = 1 })
    assert.is_nil(err)
    assert.are.equal(0, removed)
    assert.are.equal("keep", h.read(outside))
    assert.is_not_nil(vim.uv.fs_lstat(link))
    assert.is_not_nil(vim.uv.fs_stat(dir .. "/held-01a2-dd.json"))
  end)

  it("treats a missing STATE dir as nothing to do", function()
    vim.env.REX_BRIDGE_STATE = dir .. "/does-not-exist"
    local removed, err = state.cleanup_stale()
    assert.is_nil(err)
    assert.are.equal(0, removed)
  end)

  it("rejects bad opts instead of raising", function()
    local removed, err = state.cleanup_stale({ max_age_days = -1 })
    assert.is_nil(removed)
    assert.are.equal("bad_opts", err.code)
    removed, err = state.cleanup_stale("14")
    assert.is_nil(removed)
    assert.are.equal("bad_opts", err.code)
  end)

  it("reports a file it cannot remove, and still removes the others", function()
    make_file("target-01a2-ee.json", 20)
    make_file("held-01a2-ee.json", 20)
    local real_unlink = vim.uv.fs_unlink
    vim.uv.fs_unlink = function(path)
      if path:find("target-", 1, true) then
        return nil, "EACCES: permission denied", "EACCES"
      end
      return real_unlink(path)
    end
    local removed, err = state.cleanup_stale()
    vim.uv.fs_unlink = real_unlink
    assert.are.equal(1, removed)
    assert.are.equal("io", err.code)
    assert.matches("EACCES", err.msg)
  end)
end)
