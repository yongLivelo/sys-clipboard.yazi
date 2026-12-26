-- Self-check for sys-clipboard.yazi's paste (runs with plain lua on a real temp dir, yazi APIs
-- stubbed): a folder pasted into itself is refused, a file pasted where it came from is kept as
-- "name (1)", overwrite replaces and trashes the old file, a failed copy leaves the original in place (also a
-- folder whose copy fails partway), a folder copies with its contents, symlinks inside a folder
-- stay links (a yanked symlink itself is copied as what it points to), and a failed copy with nothing in the way leaves nothing behind, a folder given as ".../dir/" pastes. Copies fail for real
-- (an unreadable source file), since the plugin copies with `cp -a`. A capital O/R with one file
-- is that choice (it used to skip); with several it applies to all.
-- usage: lua tests/main.lua

local fails = 0
local function check(expect, got, name)
  if expect == got then
    return
  end
  io.stderr:write("FAIL: " .. name .. "\n  expect: " .. tostring(expect) .. "\n  got:    " .. tostring(got) .. "\n")
  fails = fails + 1
end

local work = (os.getenv("TMPDIR") or "/tmp") .. "/yazi-clip-test." .. tostring(math.random(100000, 999999))
local function sh(cmd)
  local ok = os.execute(cmd)
  return ok == true or ok == 0
end
local function q(p)
  return "'" .. p:gsub("'", "'\\''") .. "'"
end
local function writef(p, s)
  local f = assert(io.open(p, "w"))
  f:write(s)
  f:close()
end
local function readf(p)
  local f = io.open(p, "r")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end
local function ls(dir)
  local p = io.popen("ls -A " .. q(dir) .. " 2>/dev/null | tr '\\n' ' '")
  local s = p:read("*a")
  p:close()
  return s
end

-- yazi stubs
local UrlMeta = {}
UrlMeta.__index = UrlMeta
UrlMeta.__tostring = function(u)
  return u.path
end
function UrlMeta:join(name)
  return setmetatable({ path = self.path .. "/" .. name }, UrlMeta)
end
_G.Url = function(p)
  return setmetatable({ path = tostring(p) }, UrlMeta)
end
local notes, titles, answers, emits = {}, {}, {}, {}
local plugin_state = {} -- one table for every ya.sync call, as in yazi
local cmd_prefix -- put before each stubbed command, e.g. a PATH with fake tools
_G.cx = { active = { current = { cwd = work } } }
_G.ya = {
  sync = function(fn)
    return function(...)
      return fn(plugin_state, ...)
    end
  end,
  input = function(o) -- an answer is the typed text, or { text } when Esc is pressed after typing it
    table.insert(titles, utf8.len(o.title) and o.title or "") -- yazi shows an empty box for a title that isn't UTF-8
    local answer = table.remove(answers, 1)
    if type(answer) == "table" then
      return answer[1], 2
    end
    return answer, 1
  end,
  notify = function(n)
    if utf8.len(n.content) then -- yazi shows nothing for text that isn't UTF-8
      table.insert(notes, n.content)
    end
  end,
  emit = function(action, args)
    table.insert(emits, action .. " " .. table.concat(args, " "))
  end,
  quote = q,
  dbg = function() end,
  err = function() end,
}
local lookups = {} -- how many times each existing path was looked up
_G.fs = {
  -- as yazi's: a symlink is itself (not a folder) unless `follow`
  cha = function(url, follow)
    local p = tostring(url)
    local link = not follow and sh("test -L " .. q(p))
    if not link and not sh("test -e " .. q(p)) then
      return nil
    end
    lookups[p] = (lookups[p] or 0) + 1
    return { is_dir = not link and sh("test -d " .. q(p)), is_link = link }
  end,
}
local commands = {} -- every stubbed command, in order
_G.Command = setmetatable({ NULL = "null", PIPED = "piped" }, { __call = function(_, prog)
  local t = { prog = prog, args = {}, stdio = {} }
  table.insert(commands, t)
  function t:arg(a)
    for _, v in ipairs(type(a) == "table" and a or { a }) do
      table.insert(self.args, v)
    end
    return self
  end
  function t:output()
    local cmd = q(self.prog)
    for _, a in ipairs(self.args) do
      cmd = cmd .. " " .. q(tostring(a))
    end
    -- never the real trash: the scripts run `gio` too, so the fake one is always first in PATH
    local ok, _, code = os.execute("export PATH=" .. q(work .. "/.gio") .. ":\"$PATH\"; " .. (cmd_prefix or "") .. cmd .. (self.input and " <" .. q(work .. "/.stdin") or "") .. " >" .. q(work .. "/.stdout") .. " 2>" .. q(work .. "/.stderr"))
    return { status = { success = ok == true or ok == 0, code = code }, stdout = readf(work .. "/.stdout"), stderr = readf(work .. "/.stderr") }
  end
  function t:stdout(v)
    self.stdio.stdout = v
    return self
  end
  function t:stderr(v)
    self.stdio.stderr = v
    return self
  end
  function t:stdin(v)
    self.stdio.stdin = v
    return self
  end
  function t:spawn()
    return {
      write_all = function(_, s)
        assert(self.stdio.stdin == "piped", "write_all without a piped stdin")
        self.input = s
        writef(work .. "/.stdin", s)
        return true
      end,
      flush = function() return true end,
      wait = function() return self:output().status end,
    }
  end
  return t
end })

local M = dofile((arg[0]:match("^(.*)/tests/[^/]+$") or ".") .. "/main.lua")
local real_paste_linux = M.paste_linux -- paste() below stubs it
-- paste these paths into `cwd`, as if they were on the clipboard
-- yazi's config folder for record_paste: action-history is installed there (removed in the last check)
local real_getenv = os.getenv
os.getenv = function(k)
  if k == "YAZI_CONFIG_HOME" then
    return work .. "/yazi-config"
  end
  if k == "XDG_SESSION_TYPE" then
    return "wayland"
  end
  return real_getenv(k)
end

-- `kind`: how yazi shows the folder (default a plain local folder; "is_search" a search view of it)
local function paste(cwd, paths, replies, kind)
  notes, answers = {}, replies or {}
  cx.active.current.cwd = { path = cwd, [kind or "is_regular"] = true }
  M.paste_linux = function()
    return paths, nil
  end
  M:paste()
  return table.concat(notes, " | ")
end

sh("rm -rf " .. q(work) .. " && mkdir -p " .. q(work .. "/.gio"))
-- `gio trash -- FILE` into work/.trash
writef(work .. "/.gio/gio", "#!/bin/sh\nmkdir -p " .. q(work .. "/.trash") .. " && mv -- \"$3\" " .. q(work .. "/.trash/") .. " 2>/dev/null\n")
sh("chmod +x " .. q(work .. "/.gio/gio"))
sh("mkdir -p " .. q(work .. "/yazi-config/plugins/action-history.yazi"))
writef(work .. "/yazi-config/plugins/action-history.yazi/main.lua", "")

-- 1) a folder pasted into itself is refused, nothing is created
sh("mkdir -p " .. q(work .. "/proj/sub"))
writef(work .. "/proj/a.txt", "A")
local msg = paste(work .. "/proj", { work .. "/proj" })
check(true, msg:find("can't paste a folder into itself", 1, true) ~= nil, "into itself: refused")
check("a.txt sub ", ls(work .. "/proj"), "into itself: nothing created")
msg = paste(work .. "/proj/sub", { work .. "/proj" })
check(true, msg:find("can't paste a folder into itself", 1, true) ~= nil, "into its subfolder: refused")
check("", ls(work .. "/proj/sub"), "into its subfolder: nothing created")

-- 2) a file pasted where it came from is kept as "name (1)", without asking
sh("mkdir -p " .. q(work .. "/same"))
writef(work .. "/same/notes.txt", "N")
msg = paste(work .. "/same", { work .. "/same/notes.txt" })
check("N", readf(work .. "/same/notes.txt"), "same place: original kept")
check("N", readf(work .. "/same/notes (1).txt"), "same place: copy as notes (1).txt")
check("Pasted 1 file(s)", msg, "same place: no error")

-- 3) overwrite replaces a different file; the old one goes to the trash, not away for good
sh("mkdir -p " .. q(work .. "/a") .. " " .. q(work .. "/b"))
writef(work .. "/a/x.txt", "NEW")
writef(work .. "/b/x.txt", "OLD")
paste(work .. "/b", { work .. "/a/x.txt" }, { "o" })
check("NEW", readf(work .. "/b/x.txt"), "overwrite: replaced")
check("x.txt ", ls(work .. "/b"), "overwrite: no backup left")
check("OLD", readf(work .. "/.trash/x.txt.yazi-overwrite-bak"), "overwrite: old file in the trash")

-- what goes to action-history: the plugin's arguments as one string (separate items would be options of
-- yazi's `plugin` action and never reach the plugin), with the replaced original for undo
check(
  "plugin action-history --action=record --kind=paste --paths='" .. work .. "/b/x.txt' --replaced='"
    .. work .. "/b/x.txt\t" .. work .. "/b/x.txt.yazi-overwrite-bak'",
  emits[#emits],
  "overwrite: recorded with the replaced original"
)

-- 4) a failed copy puts the original back
writef(work .. "/b/x.txt", "OLD")
sh("chmod 000 " .. q(work .. "/a/x.txt")) -- unreadable: the copy fails
msg = paste(work .. "/b", { work .. "/a/x.txt" }, { "o" })
sh("chmod 644 " .. q(work .. "/a/x.txt"))
check("OLD", readf(work .. "/b/x.txt"), "failed overwrite: original restored")
check("x.txt ", ls(work .. "/b"), "failed overwrite: no backup left")
check(true, msg:find("Failed to paste", 1, true) ~= nil, "failed overwrite: error shown")

-- 5) a folder copies with its contents
sh("mkdir -p " .. q(work .. "/dest"))
paste(work .. "/dest", { work .. "/proj" })
check("A", readf(work .. "/dest/proj/a.txt"), "folder: file copied")
check(true, sh("test -d " .. q(work .. "/dest/proj/sub")), "folder: subfolder copied")

-- 6) a folder overwrite whose copy fails partway puts the old folder back in its place, not
-- inside the half-copied one
sh("mkdir -p " .. q(work .. "/src/proj") .. " " .. q(work .. "/c/proj"))
writef(work .. "/src/proj/a.txt", "A")
writef(work .. "/src/proj/b.txt", "B")
writef(work .. "/c/proj/old.txt", "OLD")
sh("chmod 000 " .. q(work .. "/src/proj/b.txt")) -- a.txt copies, b.txt fails
msg = paste(work .. "/c", { work .. "/src/proj" }, { "o" })
check("old.txt ", ls(work .. "/c/proj"), "failed folder overwrite: old folder restored as it was")
check("OLD", readf(work .. "/c/proj/old.txt"), "failed folder overwrite: old contents kept")
check("proj ", ls(work .. "/c"), "failed folder overwrite: no backup left")
check(true, msg:find("Failed to paste", 1, true) ~= nil, "failed folder overwrite: error shown")

-- 7) a failed copy with nothing in the way leaves no half-made copy behind
sh("mkdir -p " .. q(work .. "/d"))
msg = paste(work .. "/d", { work .. "/src/proj" })
sh("chmod 644 " .. q(work .. "/src/proj/b.txt"))
check("", ls(work .. "/d"), "failed new paste: nothing left behind")
check(true, msg:find("Failed to paste", 1, true) ~= nil, "failed new paste: error shown")

-- 7b) the same with a read-only subfolder in the half-made copy (rm -rf alone can't empty it: the
-- broken copy stayed under the real name and the old folder as proj.yazi-overwrite-bak)
sh("mkdir -p " .. q(work .. "/ro/proj/locked"))
writef(work .. "/ro/proj/locked/a.txt", "A")
writef(work .. "/ro/proj/b.txt", "B")
sh("chmod 555 " .. q(work .. "/ro/proj/locked") .. " && chmod 000 " .. q(work .. "/ro/proj/b.txt"))
msg = paste(work .. "/c", { work .. "/ro/proj" }, { "o" })
sh("chmod -R u+rwX " .. q(work .. "/ro") .. " " .. q(work .. "/c")) -- so the last cleanup can remove them
check("old.txt ", ls(work .. "/c/proj"), "failed read-only folder overwrite: old folder restored")
check("proj ", ls(work .. "/c"), "failed read-only folder overwrite: no backup left")
check(true, msg:find("Failed to paste", 1, true) ~= nil, "failed read-only folder overwrite: error shown")

-- 7c) a drive that can't store extra permissions (ACLs) or owners makes cp fail after copying
-- everything: that copy is kept; with any other error too, or cp killed, it is removed
sh("mkdir -p " .. q(work .. "/cpbin") .. " " .. q(work .. "/acl"))
writef(work .. "/acl-src.txt", "ACL")
local function paste_with_cp(ending) -- the real copy, then this ending
  writef(work .. "/cpbin/cp", "#!/bin/sh\nPATH=/usr/bin:/bin cp \"$@\"\n"
    .. "echo \"cp: preserving permissions for 'x': Operation not supported\" >&2\n" .. ending .. "\n")
  sh("chmod +x " .. q(work .. "/cpbin/cp"))
  cmd_prefix = "PATH=" .. q(work .. "/cpbin") .. ":\"$PATH\" "
  local shown = paste(work .. "/acl", { work .. "/acl-src.txt" })
  cmd_prefix = nil
  local left = readf(work .. "/acl/acl-src.txt")
  os.remove(work .. "/acl/acl-src.txt")
  return shown:match("^%a+") .. " " .. tostring(left)
end
check("Pasted ACL", paste_with_cp("exit 1"), "permissions not storable: copy kept")
check("Pasted ACL", paste_with_cp("echo \"cp: failed to preserve ownership for 'x': Operation not supported\" >&2; exit 1"), "owner not storable: copy kept")
check("Failed nil", paste_with_cp("echo \"cp: error writing 'x': No space left on device\" >&2; exit 1"), "permissions and another error: copy removed")
check("Failed nil", paste_with_cp("kill -9 $$"), "cp killed after a permissions error: copy removed")

-- 8) symlinks inside a folder are copied as links, not followed (a link to the parent folder used
-- to nest the copy until "Too many levels of symbolic links")
sh("mkdir -p " .. q(work .. "/loop/proj") .. " " .. q(work .. "/e"))
writef(work .. "/loop/proj/a.txt", "A")
sh("ln -s .. " .. q(work .. "/loop/proj/up"))
msg = paste(work .. "/e", { work .. "/loop/proj" })
check("Pasted 1 file(s)", msg, "symlink loop: pasted without error")
check(true, sh("test -L " .. q(work .. "/e/proj/up")), "symlink loop: link copied as a link")
check("a.txt up ", ls(work .. "/e/proj"), "symlink loop: nothing nested")

-- 9) a yanked symlink (stow makes relative ones, ../../dotfiles/...) is pasted as a real copy of
-- what it points to; pasted as a link it would point nowhere from its new folder
sh("mkdir -p " .. q(work .. "/repo/conf") .. " " .. q(work .. "/home/.config") .. " " .. q(work .. "/backup"))
writef(work .. "/repo/conf/app.conf", "CONF")
sh("ln -s ../../repo/conf/app.conf " .. q(work .. "/home/.config/app.conf"))
msg = paste(work .. "/backup", { work .. "/home/.config/app.conf" })
check(false, sh("test -L " .. q(work .. "/backup/app.conf")), "yanked symlink: pasted as a real file")
check("CONF", readf(work .. "/backup/app.conf"), "yanked symlink: content copied")

-- 11) where the replaced file can't go to the trash, the paste still counts as done: it is kept
-- as name.yazi-overwrite-bak with a warning, not reported as a failed paste
writef(work .. "/b/x.txt", "OLD")
sh("mkdir -p " .. q(work .. "/.trash") .. " && chmod 555 " .. q(work .. "/.trash")) -- the fake trash refuses
msg = paste(work .. "/b", { work .. "/a/x.txt" }, { "o" })
sh("chmod 755 " .. q(work .. "/.trash"))
check("NEW", readf(work .. "/b/x.txt"), "untrashable overwrite: replaced")
check("OLD", readf(work .. "/b/x.txt.yazi-overwrite-bak"), "untrashable overwrite: old file kept")
check(nil, msg:find("Failed to paste", 1, true), "untrashable overwrite: not called a failed paste")
check(true, msg:find("kept it at", 1, true) ~= nil, "untrashable overwrite: says where the old file is")
check(
  "plugin action-history --action=record --kind=paste --paths='" .. work .. "/b/x.txt'",
  emits[#emits],
  "untrashable overwrite: recorded without a replaced file (it isn't in the trash)"
)

-- 10) a folder on the clipboard as ".../dir/" (trailing slash) is pasted, not skipped silently
sh("mkdir -p " .. q(work .. "/g"))
msg = paste(work .. "/g", { work .. "/proj/" })
check("Pasted 1 file(s)", msg, "trailing slash: pasted")
check("A", readf(work .. "/g/proj/a.txt"), "trailing slash: folder copied by its name")

-- 12) a capital answer with one file is that choice too (O overwrites, R renames), never a skip
writef(work .. "/b/x.txt", "OLD")
paste(work .. "/b", { work .. "/a/x.txt" }, { "O" })
check("NEW", readf(work .. "/b/x.txt"), "capital O with one file: overwritten")
writef(work .. "/b/x.txt", "OLD")
paste(work .. "/b", { work .. "/a/x.txt" }, { "R" })
check("NEW", readf(work .. "/b/x (1).txt"), "capital R with one file: renamed copy")
-- with several files a capital still applies to all: one answer, both overwritten
writef(work .. "/a/y.txt", "NEWY")
writef(work .. "/b/x.txt", "OLD")
writef(work .. "/b/y.txt", "OLDY")
paste(work .. "/b", { work .. "/a/x.txt", work .. "/a/y.txt" }, { "O" })
check("NEW NEWY", readf(work .. "/b/x.txt") .. " " .. readf(work .. "/b/y.txt"), "capital O with two files: both overwritten")
check("(o)verwrite (r)ename (s)kip (O/R/S=all): x.txt exists", titles[#titles], "question with two files: the choices come first")

-- 12b) the question starts with its choices: after a long name they were cut off at the terminal's edge, which
-- left what looks like a prompt for a new name, and a name typed there ("other.pdf") overwrote the file
writef(work .. "/b/x.txt", "OLD")
msg = paste(work .. "/b", { work .. "/a/x.txt" }, { "other.pdf" })
check("(o)verwrite (r)ename (s)kip: x.txt exists", titles[#titles], "question: the choices come first")
check("Skipped 1 file(s)", msg, "a file name typed as the answer: skipped")
check("OLD", readf(work .. "/b/x.txt"), "a file name typed as the answer: old file kept")
paste(work .. "/b", { work .. "/a/x.txt" }, { "overwrite" })
check("NEW", readf(work .. "/b/x.txt"), "a whole word as the answer: overwritten")

-- a long name keeps its end in the question: "... week 01.pdf" and "... week 02.pdf" asked the same one
local long = "Lecture notes on distributed systems - week 01.pdf"
writef(work .. "/a/" .. long, "NEW")
writef(work .. "/b/" .. long, "OLD")
paste(work .. "/b", { work .. "/a/" .. long }, { "s" })
check("(o)verwrite (r)ename (s)kip: Lecture no…ted systems - week 01.pdf exists", titles[#titles], "question: a long name keeps its end")

-- "R" with several files renames them all: one answer, both old files kept
sh("mkdir -p " .. q(work .. "/ra"))
writef(work .. "/ra/x.txt", "OLD")
writef(work .. "/ra/y.txt", "OLDY")
paste(work .. "/ra", { work .. "/a/x.txt", work .. "/a/y.txt" }, { "R" })
check("OLD OLDY", readf(work .. "/ra/x.txt") .. " " .. readf(work .. "/ra/y.txt"), "capital R with two files: old ones kept")
check("x (1).txt x.txt y (1).txt y.txt ", ls(work .. "/ra"), "capital R with two files: both renamed")
-- Esc after typing "o" is a skip, not that "o"
msg = paste(work .. "/ra", { work .. "/a/x.txt" }, { { "o" } })
check("Skipped 1 file(s)", msg, "Esc on a conflict: skipped")
check("OLD", readf(work .. "/ra/x.txt"), "Esc on a conflict: old file kept")

-- 12c) a name too long for our suffix (255 bytes at most) can be overwritten too: its backup's name is cut
-- between two characters (undo needs valid UTF-8), short enough for the trash to add ".trashinfo"
long = "a" .. ("\u{e9}"):rep(120) .. ".txt"
writef(work .. "/a/" .. long, "NEW")
writef(work .. "/b/" .. long, "OLD")
msg = paste(work .. "/b", { work .. "/a/" .. long }, { "o" })
check("Pasted 1 file(s)", msg, "long name: overwritten")
check("NEW", readf(work .. "/b/" .. long), "long name: replaced")
local bak = emits[#emits]:match("\t" .. work:gsub("%p", "%%%0") .. "/b/([^/]+%.yazi%-overwrite%-bak)'$") or ""
check("OLD", readf(work .. "/.trash/" .. bak), "long name: old file in the trash under the recorded name")
check(true, #bak <= 245 and utf8.len(bak) ~= nil, "long name: backup's name fits the trash and is valid UTF-8")
os.remove(work .. "/b/" .. long)
-- two such names alike up to the cut, in one paste: with one backup name for both, undo put the second file's
-- original back under the first one's name and left the first one's in the trash
local pair, baks = {}, {}
for i = 1, 2 do
  local name = ("\u{e9}"):rep(115) .. i
  pair[i] = work .. "/a/" .. name
  writef(pair[i], "NEW")
  writef(work .. "/b/" .. name, "OLD" .. i)
end
paste(work .. "/b", pair, { "O" })
for path in emits[#emits]:gmatch("\t([^\n']+)") do
  table.insert(baks, readf(work .. "/.trash/" .. path:match("[^/]+$")))
end
check("OLD1 OLD2", table.concat(baks, " "), "two long names alike up to the cut: each original recorded under its own name")
os.remove(work .. "/b/" .. pair[1]:match("[^/]+$"))
os.remove(work .. "/b/" .. pair[2]:match("[^/]+$"))
-- one that is no valid UTF-8 at all has nowhere to cut: it must not search forever
long = ("\x80"):rep(240)
writef(work .. "/a/" .. long, "NEW")
writef(work .. "/b/" .. long, "OLD")
paste(work .. "/b", { work .. "/a/" .. long }, { "o" })
check("NEW", readf(work .. "/b/" .. long), "long non-UTF-8 name: replaced")
os.remove(work .. "/b/" .. long)

-- 13) two sources with the same name, "overwrite all": the second never replaces the first's copy (whose
-- backup would share the first one's name in the trash), it is kept as "x (1).txt"
sh("mkdir -p " .. q(work .. "/h") .. " " .. q(work .. "/c2"))
writef(work .. "/c2/x.txt", "C2")
writef(work .. "/h/x.txt", "OLD")
paste(work .. "/h", { work .. "/a/x.txt", work .. "/c2/x.txt" }, { "O" })
check("NEW C2", readf(work .. "/h/x.txt") .. " " .. tostring(readf(work .. "/h/x (1).txt")), "same name twice: both kept")
check("x (1).txt x.txt ", ls(work .. "/h"), "same name twice: no extra backup")

-- 13b) on a drive that ignores case, "README.md" is taken by the copy of "Readme.md" this paste just made: with
-- "overwrite all" that copy went to the trash, and "Pasted 2 file(s)" left one. Here a hard link stands in for
-- the second spelling
sh("mkdir -p " .. q(work .. "/ci"))
writef(work .. "/ci/z.txt", "OLD")
local plain_copy = M.copy_path
M.copy_path = function(...)
  local ok, err, old = plain_copy(...)
  sh("ln " .. q(work .. "/ci/x.txt") .. " " .. q(work .. "/ci/y.txt") .. " 2>/dev/null")
  return ok, err, old
end
writef(work .. "/a/z.txt", "NEWZ")
paste(work .. "/ci", { work .. "/a/z.txt", work .. "/a/x.txt", work .. "/a/y.txt" }, { "O" })
M.copy_path = plain_copy
check("NEWZ NEW NEWY", readf(work .. "/ci/z.txt") .. " " .. readf(work .. "/ci/x.txt") .. " " .. tostring(readf(work .. "/ci/y (1).txt")), "two spellings of one name: both copies kept")

-- 14) a folder renamed keeps its whole name: "my.dir (1)", not "my (1).dir"
sh("mkdir -p " .. q(work .. "/src2/my.dir") .. " " .. q(work .. "/i/my.dir"))
paste(work .. "/i", { work .. "/src2/my.dir" }, { "r" })
check(true, sh("test -d " .. q(work .. "/i/my.dir (1)")), "folder rename: my.dir (1)")

-- 15) pasted where it came from through a symlinked folder: kept as "name (1)" without asking
sh("mkdir -p " .. q(work .. "/real") .. " && ln -s real " .. q(work .. "/via"))
writef(work .. "/real/n.txt", "N")
msg = paste(work .. "/via", { work .. "/real/n.txt" }, { "o" }) -- an "o" here would be wrong: must not be asked
check("N", readf(work .. "/real/n.txt"), "symlinked same place: original kept")
check("N", readf(work .. "/real/n (1).txt"), "symlinked same place: copy as n (1).txt")
check("Pasted 1 file(s)", msg, "symlinked same place: no error")

-- 16) a file:// link to another machine is not pasted as a local path
local host = readf("/proc/sys/kernel/hostname"):gsub("%s+$", "")
local got = M:parse_uri_list("file:///a\r\nfile://localhost/b\r\nfile://" .. host .. "/c\r\nfile://elsewhere/d\r\n")
check("/a /b /c", table.concat(got, " "), "uri hosts: only this machine's")

-- 17) in a search view the paste lands in the searched folder (its url "search://..." is no path);
-- in a remote folder (sftp://) nothing is written to the same path on this machine
sh("mkdir -p " .. q(work .. "/s") .. " " .. q(work .. "/r"))
msg = paste(work .. "/s", { work .. "/a/x.txt" }, {}, "is_search")
check("Pasted 1 file(s)", msg, "search view: pasted")
check("NEW", readf(work .. "/s/x.txt"), "search view: into the searched folder")
msg = paste(work .. "/r", { work .. "/a/x.txt" }, {}, "is_remote")
check("Can't paste here: not a local folder", msg, "remote folder: refused")
check("", ls(work .. "/r"), "remote folder: nothing written locally")

-- 18) a source that is also where another item lands is never overwritten: with "overwrite all", the
-- original here went to the trash before its own copy, so it was never pasted
sh("mkdir -p " .. q(work .. "/k"))
writef(work .. "/k/x.txt", "ORIG")
paste(work .. "/k", { work .. "/a/x.txt", work .. "/k/x.txt" }, { "O" })
check("ORIG NEW ORIG", readf(work .. "/k/x.txt") .. " " .. tostring(readf(work .. "/k/x (1).txt")) .. " "
  .. tostring(readf(work .. "/k/x (2).txt")), "source also a dest: nothing replaced")
-- the same when that source is written another way ("k//x.txt", "sub/../x.txt")
sh("rm -rf " .. q(work .. "/k") .. " && mkdir -p " .. q(work .. "/k"))
writef(work .. "/k/x.txt", "ORIG")
paste(work .. "/k", { work .. "/a/x.txt", work .. "/k//x.txt" }, { "O" })
check("ORIG NEW ORIG", readf(work .. "/k/x.txt") .. " " .. tostring(readf(work .. "/k/x (1).txt")) .. " "
  .. tostring(readf(work .. "/k/x (2).txt")), "source also a dest, written another way: nothing replaced")

-- 19) a folder pasted into itself through a symlinked folder is refused up front (cp failed with
-- "will not create hard link")
sh("mkdir -p " .. q(work .. "/real3/sub") .. " && ln -s real3/sub " .. q(work .. "/via3"))
msg = paste(work .. "/via3", { work .. "/real3" })
check(true, msg:find("can't paste a folder into itself", 1, true) ~= nil, "symlinked into itself: refused")
check("", ls(work .. "/real3/sub"), "symlinked into itself: nothing created")
-- but a folder pasted into a symlink inside it that points elsewhere lands outside it: pasted (the
-- check compared the paths as written and refused it as into itself)
sh("mkdir -p " .. q(work .. "/s4") .. " " .. q(work .. "/out4") .. " && ln -s ../out4 " .. q(work .. "/s4/link"))
msg = paste(work .. "/s4/link", { work .. "/s4" })
check("Pasted 1 file(s)", msg, "into a symlink inside it pointing elsewhere: pasted")
check(true, sh("test -L " .. q(work .. "/out4/s4/link")), "into a symlink inside it pointing elsewhere: copied there")
-- a yanked link to "/" holds every folder, so its paste is refused as into itself (the check looked
-- for "//" and copied the whole disk); checked on is_inside so a regression here copies nothing
sh("ln -s / " .. q(work .. "/rootlink"))
check(true, M:is_inside(work, work .. "/rootlink"), "link to /: every folder is inside it")

-- the same for a yanked link to that folder; a plain file holds nothing, so it skips that check (a
-- shell and two realpaths per file: half the time of a big paste)
sh("ln -s real3 " .. q(work .. "/link3"))
msg = paste(work .. "/real3", { work .. "/link3" })
check(true, msg:find("can't paste a folder into itself", 1, true) ~= nil, "link to a folder into itself: refused")
local real_is_inside, inside_checks = M.is_inside, 0
M.is_inside = function(...)
  inside_checks = inside_checks + 1
  return real_is_inside(...)
end
msg = paste(work .. "/out4", { work .. "/a/x.txt" })
M.is_inside = real_is_inside
check("Pasted 1 file(s)", msg, "plain file: pasted")
check(0, inside_checks, "plain file: no into-itself check")

-- 20) overwriting a folder that holds the source is refused (moving it aside took the source along)
sh("mkdir -p " .. q(work .. "/m/d/d"))
writef(work .. "/m/d/d/f.txt", "F")
msg = paste(work .. "/m", { work .. "/m/d/d" }, { "o" })
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite parent of source: refused")
check("F", readf(work .. "/m/d/d/f.txt"), "overwrite parent of source: untouched")
check("d ", ls(work .. "/m"), "overwrite parent of source: no backup left")

-- 22) a name with a line break is not recorded for undo (the list is newline separated: undo would
-- act on the pieces as paths)
writef(work .. "/a/two\nlines.txt", "T")
local n = #emits
msg = paste(work .. "/b", { work .. "/a/two\nlines.txt" }, {})
check("T", readf(work .. "/b/two\nlines.txt"), "newline name: pasted")
check(n, #emits, "newline name: not recorded")
check(true, msg:find("Not recorded for undo", 1, true) ~= nil, "newline name: says so")

-- 22b) nor is a name that isn't valid UTF-8: yazi can't pass it to action-history, and the whole
-- paste's record was lost with it ("Unknown history action: nil")
writef(work .. "/a/caf\xe9.txt", "E")
n = #emits
msg = paste(work .. "/b", { work .. "/a/caf\xe9.txt" }, {})
check("E", readf(work .. "/b/caf\xe9.txt"), "non-UTF-8 name: pasted")
check(n, #emits, "non-UTF-8 name: not recorded")
check(true, msg:find("Not recorded for undo", 1, true) ~= nil, "non-UTF-8 name: says so")

-- 22c) such a name is still shown, with "?" for the odd bytes, in the question, the kept-file warning
-- and the error (yazi shows nothing for text that isn't UTF-8: a failed paste looked like a good one)
sh("mkdir -p " .. q(work .. "/.trash") .. " && chmod 555 " .. q(work .. "/.trash"))
msg = paste(work .. "/b", { work .. "/a/caf\xe9.txt" }, { "o" })
sh("chmod 755 " .. q(work .. "/.trash"))
check("(o)verwrite (r)ename (s)kip: caf?.txt exists", titles[#titles], "non-UTF-8 name: question shown")
check(true, msg:find("caf?.txt.yazi-overwrite-bak", 1, true) ~= nil, "non-UTF-8 name: kept-file warning shown")
sh("mkdir -p " .. q(work .. "/bad") .. " && chmod 000 " .. q(work .. "/a/caf\xe9.txt"))
msg = paste(work .. "/bad", { work .. "/a/caf\xe9.txt" })
sh("chmod 644 " .. q(work .. "/a/caf\xe9.txt"))
check(true, msg:find("Failed to paste 1 item(s):\ncaf?.txt", 1, true) ~= nil, "non-UTF-8 name: error shown")

-- 23) clipboard reads go through `timeout`; one cut off says the clipboard didn't answer
local real_run = M.run_command
local ran
M.run_command = function(_, prog)
  ran = prog
  return { status = { success = false, code = 124 }, stdout = "", stderr = "" }, nil
end
local _, perr = real_paste_linux(M)
M.run_command = real_run
check("timeout", ran, "hung clipboard: read under timeout")
check(true, (perr or ""):find("didn't answer", 1, true) ~= nil, "hung clipboard: says so")

-- 24) file:/path (no host part) is a local path; host names ignore case
got = M:parse_uri_list("file:/e\r\nfile://" .. host:upper() .. "/f\r\nfile://LocalHost/g\r\n")
check("/e /f /g", table.concat(got, " "), "uri forms: file:/path and host case")

-- "file:///" is reported as not a file (it was dropped without a word); "//" is one slash: yazi takes
-- "dir://f" for an address of its own, and the whole paste crashed
got = M:parse_uri_list("file:///\r\nfile:///dir%3A//f.txt\r\nfile:////h\r\n")
check("/ /dir:/f.txt /h", table.concat(got, " "), "uri forms: / alone and doubled slashes")

-- 24b) a path sent to other apps as a file:// link reads back as the same path
check("file:///a%20b%25%C3%A9%23.txt", M:path_to_file_uri("/a b%é#.txt"), "file link: special characters coded")
check("/a b%é#.txt", M:parse_uri_list(M:path_to_file_uri("/a b%é#.txt"))[1], "file link: same path back")

-- 25) overwriting a folder that holds a later source of the same paste is refused: moved aside and
-- trashed first, that source was gone before its turn
sh("mkdir -p " .. q(work .. "/n/x") .. " " .. q(work .. "/o/x"))
writef(work .. "/n/x/f.txt", "F")
msg = paste(work .. "/n", { work .. "/o/x", work .. "/n/x/f.txt" }, { "O" })
check("F", readf(work .. "/n/x/f.txt"), "overwrite folder holding a later source: source untouched")
check("F", readf(work .. "/n/f.txt"), "overwrite folder holding a later source: that source pasted")
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite folder holding a later source: refused")

-- the same when that later source is written another way ("n//x/f.txt"): its folder went to the
-- trash and the source pasted was the new folder's f.txt
sh("rm -rf " .. q(work .. "/n") .. " " .. q(work .. "/o") .. " && mkdir -p " .. q(work .. "/n/x") .. " " .. q(work .. "/o/x"))
writef(work .. "/n/x/f.txt", "F")
writef(work .. "/o/x/f.txt", "OTHER")
msg = paste(work .. "/n", { work .. "/o/x", work .. "/n//x/f.txt" }, { "O" })
check("F F", readf(work .. "/n/x/f.txt") .. " " .. tostring(readf(work .. "/n/f.txt")), "overwrite folder holding a later source written another way: untouched and pasted")
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite folder holding a later source written another way: refused")

-- the same when that later source is a symlink written another way ("n//x/link"): resolving the
-- link looked outside the folder, so the link went to the trash with it and the new folder's "link"
-- was pasted in its place
sh("rm -rf " .. q(work .. "/n") .. " " .. q(work .. "/o") .. " && mkdir -p " .. q(work .. "/n/x") .. " " .. q(work .. "/o/x") .. " " .. q(work .. "/t"))
writef(work .. "/t/f.txt", "T")
sh("ln -s ../../t/f.txt " .. q(work .. "/n/x/link"))
writef(work .. "/o/x/link", "OTHER")
msg = paste(work .. "/n", { work .. "/o/x", work .. "/n//x/link" }, { "O" })
check("T T", tostring(readf(work .. "/n/x/link")) .. " " .. tostring(readf(work .. "/n/link")), "overwrite folder holding a later symlink source written another way: untouched and pasted")
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite folder holding a later symlink source written another way: refused")

-- the same when the replaced thing is a symlink to a folder and the later source goes through it
-- written another way ("n//x/f.txt"): the link went to the trash and the new folder's f.txt was pasted
sh("rm -rf " .. q(work .. "/n") .. " " .. q(work .. "/o") .. " && mkdir -p " .. q(work .. "/n") .. " " .. q(work .. "/o/x") .. " " .. q(work .. "/t"))
writef(work .. "/t/f.txt", "T")
sh("ln -s ../t " .. q(work .. "/n/x"))
writef(work .. "/o/x/f.txt", "OTHER")
msg = paste(work .. "/n", { work .. "/o/x", work .. "/n//x/f.txt" }, { "O" })
check("T T", tostring(readf(work .. "/n/x/f.txt")) .. " " .. tostring(readf(work .. "/n/f.txt")), "overwrite symlinked folder holding a later source: untouched and pasted")
check(true, sh("test -L " .. q(work .. "/n/x")), "overwrite symlinked folder holding a later source: link kept")
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite symlinked folder holding a later source: refused")
-- but a later source in the link's target, not reached through the link, doesn't stop the overwrite
sh("rm -f " .. q(work .. "/n/f.txt"))
msg = paste(work .. "/n", { work .. "/o/x", work .. "/t/f.txt" }, { "O" })
check("OTHER T", tostring(readf(work .. "/n/x/f.txt")) .. " " .. tostring(readf(work .. "/n/f.txt")), "overwrite symlinked folder, source in its target: both pasted")
check(true, sh("test -L " .. q(work .. "/.trash/x.yazi-overwrite-bak")), "overwrite symlinked folder, source in its target: link in the trash")

-- the same when the later source is a symlink outside that folder leading into it
sh("rm -rf " .. q(work .. "/n") .. " " .. q(work .. "/o") .. " && mkdir -p " .. q(work .. "/n/x") .. " " .. q(work .. "/o/x"))
writef(work .. "/n/x/f.txt", "F")
sh("ln -s ../n/x/f.txt " .. q(work .. "/o/link"))
msg = paste(work .. "/n", { work .. "/o/x", work .. "/o/link" }, { "O" })
check("F F", tostring(readf(work .. "/n/x/f.txt")) .. " " .. tostring(readf(work .. "/n/link")), "overwrite folder a later symlink source leads into: untouched and pasted")
check(true, msg:find("can't replace a folder with something inside it", 1, true) ~= nil, "overwrite folder a later symlink source leads into: refused")

-- 25b) a folder holding a source already pasted earlier in the same paste can be overwritten: that
-- source is copied, nothing of this paste is lost (it was refused as "something inside it")
sh("mkdir -p " .. q(work .. "/w/d") .. " " .. q(work .. "/x/d"))
writef(work .. "/w/d/f.txt", "F")
writef(work .. "/x/d/new.txt", "NEW")
msg = paste(work .. "/w", { work .. "/w/d/f.txt", work .. "/x/d" }, { "O" })
check("Pasted 2 file(s)", msg, "overwrite folder holding an earlier source: no error")
check("F new.txt ", readf(work .. "/w/f.txt") .. " " .. ls(work .. "/w/d"), "overwrite folder holding an earlier source: both pasted")

-- 26) a missing wl-paste/xclip (`timeout` exits 127) says the command failed, not "No files or image"
M.run_command = function()
  return { status = { success = false, code = 127 }, stdout = "", stderr = "" }, nil
end
_, perr = real_paste_linux(M)
M.run_command = real_run
check(true, (perr or ""):find("Run command failed", 1, true) ~= nil, "clipboard tool missing: says so")

-- 26b) copy with wl-copy missing (sh exits 127) names the missing tool, not "sh exited with code 127"
M.run_command = function()
  return nil, "Run command failed: sh exited with code 127"
end
_G.cx.yanked = { { url = { path = work .. "/a/x.txt", is_regular = true } } }
notes = {}
M:copy()
M.run_command = real_run
check("Run command failed: wl-copy not found", table.concat(notes, " | "), "copy tool missing: names it")

-- copy hands every yanked local file to wl-copy as a link, typed as a file list, with stdout and stderr on
-- NULL: wl-copy stays in the background holding them, so a pipe would hang the copy
sh("mkdir -p " .. q(work .. "/bin"))
writef(work .. "/bin/wl-copy", "#!/bin/sh\necho \"$@\" >" .. q(work .. "/wl.args") .. "\ncat >" .. q(work .. "/wl.in") .. "\n")
sh("chmod +x " .. q(work .. "/bin/wl-copy"))
_G.cx.yanked = { { url = { path = "/y/a b.txt", is_regular = true } }, { url = { path = "/y/é.txt", is_search = true } },
  { url = { path = "/y/remote.txt", is_regular = false } } } -- sftp://: that path isn't this machine's file
notes = {}
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
M:copy()
cmd_prefix = nil
check("", table.concat(notes, " | "), "copy: no error")
check("file:///y/a%20b.txt\r\nfile:///y/%C3%A9.txt\r\n", readf(work .. "/wl.in"), "copy: every local file sent, no remote one")
check("-t text/uri-list\n", readf(work .. "/wl.args"), "copy: sent as a file list")
check("null null", tostring(commands[#commands].stdio.stdout) .. " " .. tostring(commands[#commands].stdio.stderr), "copy: stdout and stderr on NULL")

-- a selection too long for a command's arguments is copied whole
_G.cx.yanked = {}
for i = 1, 16000 do
  cx.yanked[i] = { url = { path = "/y/" .. ("d"):rep(150) .. i, is_regular = true } }
end
notes = {}
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
M:copy()
cmd_prefix = nil
check("", table.concat(notes, " | "), "copy 16000 files: no error")
local _, sent = (readf(work .. "/wl.in") or ""):gsub("\r\n", "")
check(16000, sent, "copy 16000 files: all sent")

-- paste reads the clipboard with wl-paste: the file list when there is one, else an image
sh("mkdir -p " .. q(work .. "/clip"))
writef(work .. "/bin/wl-paste", "#!/bin/sh\ncase \"$*\" in\n'-t text/uri-list') cat " .. q(work .. "/wl.uris")
  .. ";;\n--list-types) printf 'text/html\\nimage/png\\n';;\n'-t image/png') printf IMG;;\n*) exit 1;;\nesac\n")
sh("chmod +x " .. q(work .. "/bin/wl-paste"))
writef(work .. "/wl.uris", "file://" .. work .. "/a/x.txt\r\n")
M.paste_linux = real_paste_linux
cx.active.current.cwd = { path = work .. "/clip", is_regular = true }
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
notes = {}
M:paste()
check("Pasted 1 file(s)", table.concat(notes, " | "), "clipboard file: pasted")
check("NEW", readf(work .. "/clip/x.txt"), "clipboard file: content copied")
os.remove(work .. "/wl.uris") -- no file list: wl-paste fails, as with an image on the clipboard
notes, answers = {}, { "pic" }
M:paste()
check("Saved image: pic.png", table.concat(notes, " | "), "clipboard image: saved")
check("IMG", readf(work .. "/clip/pic.png"), "clipboard image: content saved")

-- an entry that isn't a file on this machine (a network share, another host) is named, not left out without a word;
-- a comment, a blank line and a stray NUL are no entries
writef(work .. "/wl.uris", "# a comment\r\nsmb://server/a%20b.txt\r\nfile://" .. work .. "/a/y.txt\r\nsftp://me@elsewhere/c\r\n"
  .. "file://elsewhere/d\r\n \r\n\0\r\n")
notes = {}
M:paste()
check("Pasted 1 file(s) | Failed to paste 3 item(s):\nsmb://server/a%20b.txt: not a local file\n"
  .. "sftp://me@elsewhere/c: not a local file\nfile://elsewhere/d: not a local file", table.concat(notes, " | "), "not local: named, the local file pasted")
check("NEWY", readf(work .. "/clip/y.txt"), "not local: the local file's content copied")
-- alone, with an image on the clipboard too (a browser's, beside its web address): the image is meant
writef(work .. "/wl.uris", "https://server/web.png\r\n")
notes, answers = {}, { "web" }
M:paste()
check("Saved image: web.png", table.concat(notes, " | "), "web address with its image: the image is pasted")
-- and without an image: named, instead of "No files or image in clipboard"
local real_detect = M.detect_clipboard_image
M.detect_clipboard_image = function() end
notes = {}
M:paste()
M.detect_clipboard_image = real_detect
check("Failed to paste 1 item(s):\nhttps://server/web.png: not a local file", table.concat(notes, " | "), "only an entry that isn't local: named")
cmd_prefix = nil

-- 26c) an image read cut off by `timeout` (frozen clipboard app) says the clipboard didn't answer, not
-- "sh exited with code 1", and leaves no partial image
sh("mkdir -p " .. q(work .. "/bin") .. " && printf '#!/bin/sh\\nprintf partial; exit 124\\n' > " .. q(work .. "/bin/timeout")
  .. " && chmod +x " .. q(work .. "/bin/timeout"))
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
local iok, ierr = M:save_clipboard_image("wayland", "image/png", work .. "/b/shot.png")
cmd_prefix = nil
check(false, iok, "frozen image read: failed")
check(true, (ierr or ""):find("didn't answer", 1, true) ~= nil, "frozen image read: says the clipboard didn't answer")
check(nil, readf(work .. "/b/shot.png"), "frozen image read: no partial image left")

-- 26d) a clipboard image saved over a file: the old file goes to the trash; when the save fails it is
-- put back
local function paste_image_over(fake_timeout, replies)
  writef(work .. "/b/shot.png", "OLD")
  writef(work .. "/bin/timeout", "#!/bin/sh\n" .. fake_timeout .. "\n") -- stays executable
  notes, answers = {}, replies or { "shot.png", "o" }
  local real_detect = M.detect_clipboard_image
  M.detect_clipboard_image = function()
    return "wayland", "image/png", "png"
  end
  cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
  M:paste_image(work .. "/b")
  cmd_prefix = nil
  M.detect_clipboard_image = real_detect
  return table.concat(notes, " | ")
end
local trashed = work .. "/.trash/shot.png.yazi-overwrite-bak"
check("Saved image: shot.png", paste_image_over("printf IMG"), "image overwrite: saved")
check("IMG", readf(work .. "/b/shot.png"), "image overwrite: replaced")
check("OLD", readf(trashed), "image overwrite: old file in the trash")
check(
  "plugin action-history --action=record --kind=paste --paths='" .. work .. "/b/shot.png' --replaced='"
    .. work .. "/b/shot.png\t" .. work .. "/b/shot.png.yazi-overwrite-bak'",
  emits[#emits],
  "image overwrite: recorded with the replaced file"
)
os.remove(trashed)
msg = paste_image_over("printf partial; exit 1")
check(true, msg:find("Image paste failed", 1, true) ~= nil, "failed image overwrite: error shown")
check("OLD", readf(work .. "/b/shot.png"), "failed image overwrite: original restored")
check(nil, readf(work .. "/b/shot.png.yazi-overwrite-bak"), "failed image overwrite: no backup left")
check(nil, readf(trashed), "failed image overwrite: original not trashed")

-- where the old file can't go to the trash it is kept, and the message says where
sh("chmod 555 " .. q(work .. "/.trash"))
msg = paste_image_over("printf IMG")
sh("chmod 755 " .. q(work .. "/.trash"))
check(true, msg:find("kept it at " .. work .. "/b/shot.png.yazi-overwrite-bak", 1, true) ~= nil, "untrashable image overwrite: says where the old file is")
check("IMG OLD", readf(work .. "/b/shot.png") .. " " .. tostring(readf(work .. "/b/shot.png.yazi-overwrite-bak")), "untrashable image overwrite: both there")
os.remove(work .. "/b/shot.png.yazi-overwrite-bak")

-- a read that sends nothing but exits 0 is a failed save, not an empty image
msg = paste_image_over("exit 0")
check(true, msg:find("Image paste failed", 1, true) ~= nil, "empty image: error shown")
check("OLD", readf(work .. "/b/shot.png"), "empty image: original restored")
check(nil, readf(trashed), "empty image: original not trashed")

-- a failed save says why, not only "sh exited with code 1"
sh("mkdir -p " .. q(work .. "/noimg") .. " && chmod 555 " .. q(work .. "/noimg"))
writef(work .. "/bin/timeout", "#!/bin/sh\nprintf IMG\n")
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
_, ierr = M:save_clipboard_image("wayland", "image/png", work .. "/noimg/shot.png")
check(true, (ierr or ""):find("Permission denied", 1, true) ~= nil, "image into a read-only folder: says why")
writef(work .. "/bin/timeout", "#!/bin/sh\necho late >&2; exit 124\n")
_, ierr = M:save_clipboard_image("wayland", "image/png", work .. "/b/late.png")
check(true, (ierr or ""):find("didn't answer", 1, true) ~= nil, "frozen image read that printed something: says the clipboard didn't answer")
cmd_prefix = nil

-- Esc on the image's name saves nothing
check("", paste_image_over("printf IMG", { { "esc.png" } }), "Esc on the image name: no message")
check(nil, readf(work .. "/b/esc.png"), "Esc on the image name: nothing saved")
-- the image type is picked from the clipboard's list, which also names other types
check("image/png png", table.concat({ M:match_image_mime("text/html\nimage/png\n") }, " "), "image type: found in the list")
check(nil, (M:match_image_mime("text/html\ntext/plain\n")), "image type: none in the list")

-- 26d2) something already at the target when the write starts (made by another program meanwhile) is
-- never written over, nor removed as a failed write's leftover
writef(work .. "/b/taken", "THEIRS")
check(false, (M:copy_path(work .. "/a/x.txt", work .. "/b/taken")), "copy onto a taken path: refused")
check("THEIRS", readf(work .. "/b/taken"), "copy onto a taken path: file kept")
check(false, (M:copy_path(work .. "/a/missing", work .. "/b/taken")), "failing copy onto a taken path: refused")
check("THEIRS", readf(work .. "/b/taken"), "failing copy onto a taken path: file kept")
writef(work .. "/bin/timeout", "#!/bin/sh\nprintf IMG\n")
cmd_prefix = "PATH=" .. q(work .. "/bin") .. ":\"$PATH\" "
check(false, (M:save_clipboard_image("wayland", "image/png", work .. "/b/taken")), "image onto a taken path: refused")
cmd_prefix = nil
check("THEIRS", readf(work .. "/b/taken"), "image onto a taken path: file kept")

-- 26e) sources are read up front, not again for every taken name (1000 files over existing ones took minutes)
sh("mkdir -p " .. q(work .. "/m1") .. " " .. q(work .. "/m2"))
local many = {}
for i = 1, 5 do
  many[i] = work .. "/m1/" .. i
  writef(many[i], "NEW")
  writef(work .. "/m2/" .. i, "OLD")
end
commands = {}
check("Skipped 5 file(s)", paste(work .. "/m2", many, { "S" }), "many taken names: skipped")
local reads = 0
for _, c in ipairs(commands) do
  for _, a in ipairs(c.args) do
    reads = reads + (a == many[5] and 1 or 0)
  end
end
check(2, reads, "many taken names: each source read once as itself and once followed")

-- nor is each one looked up again for every overwritten folder (500 folders took over 30 s)
many = {}
for i = 1, 5 do
  many[i] = work .. "/m3/" .. i
  sh("mkdir -p " .. q(many[i]) .. " " .. q(work .. "/m4/" .. i))
end
lookups = {}
check("Pasted 5 file(s)", paste(work .. "/m4", many, { "O" }), "many taken folders: overwritten")
check(lookups[many[1]], lookups[many[5]], "many taken folders: the last looked up no more than the first")

-- 26f) the ids of more sources than fit in one command's arguments are all read (none were, so a source
-- in the target folder written another way was overwritten)
many = {}
for i = 1, 16000 do
  many[i] = "/y/" .. ("d"):rep(150) .. i
end
many[#many + 1] = work .. "/a/x.txt"
check(true, next(M:file_ids(many, true)) ~= nil, "16000 sources: ids read")

-- 26g) a file pasted onto a link to it asks, and "overwrite" replaces only the link (it was always kept
-- as "app (1).conf")
sh("mkdir -p " .. q(work .. "/ln") .. " " .. q(work .. "/ln2") .. " && ln -s ../repo/conf/app.conf " .. q(work .. "/ln/app.conf"))
msg = paste(work .. "/ln", { work .. "/repo/conf/app.conf" }, { "o" })
check("Pasted 1 file(s)", msg, "file over its link: pasted")
check("app.conf ", ls(work .. "/ln"), "file over its link: link replaced")
check(false, sh("test -L " .. q(work .. "/ln/app.conf")), "file over its link: now a real file")
check("CONF CONF", readf(work .. "/ln/app.conf") .. " " .. readf(work .. "/repo/conf/app.conf"), "file over its link: source untouched")
check(true, sh("test -L " .. q(work .. "/.trash/app.conf.yazi-overwrite-bak")), "file over its link: link in the trash")

-- a yanked link pasted where it came from through a symlinked folder is still kept as "(1)", unasked
sh("ln -sf ../repo/conf/app.conf " .. q(work .. "/ln/app.conf") .. " && ln -s ln " .. q(work .. "/vialn"))
msg = paste(work .. "/ln", { work .. "/vialn/app.conf" }, { "o" })
check("Pasted 1 file(s)", msg, "link in the same place: pasted")
check("app (1).conf app.conf ", ls(work .. "/ln"), "link in the same place: both kept")
check(true, sh("test -L " .. q(work .. "/ln/app.conf")), "link in the same place: link untouched")
-- also a link to a folder, given as ".../dir/" (that slash alone makes stat follow it)
sh("mkdir -p " .. q(work .. "/ln4") .. " && ln -s ../proj " .. q(work .. "/ln4/p") .. " && ln -s ln4 " .. q(work .. "/vialn4"))
msg = paste(work .. "/ln4", { work .. "/vialn4/p/" }, { "o" })
check("p p (1) ", ls(work .. "/ln4"), "folder link in the same place, trailing slash: both kept")
check(true, sh("test -L " .. q(work .. "/ln4/p")), "folder link in the same place, trailing slash: link untouched")

-- and a yanked link to the taken file itself: that file is what gets pasted, so it is kept too
sh("mkdir -p " .. q(work .. "/ln5") .. " && ln -s ../same/notes.txt " .. q(work .. "/ln5/notes.txt"))
sh("rm -f " .. q(work .. "/same/notes (1).txt"))
titles = {}
msg = paste(work .. "/same", { work .. "/ln5/notes.txt" }, { "o" })
check("Pasted 1 file(s) 0", msg .. " " .. #titles, "link to the taken file: pasted, unasked")
check("N N", readf(work .. "/same/notes.txt") .. " " .. tostring(readf(work .. "/same/notes (1).txt")), "link to the taken file: both kept")

-- a link that a later source leads through is not replaced: that source would paste the new file's text
sh("mkdir -p " .. q(work .. "/ln3") .. " && ln -s ../ln/app.conf " .. q(work .. "/ln2/later.conf"))
writef(work .. "/ln3/app.conf", "OTHER")
msg = paste(work .. "/ln", { work .. "/ln3/app.conf", work .. "/ln2/later.conf" }, { "O" })
check(true, msg:find("can't replace a link that a pasted item goes through", 1, true) ~= nil, "link a later source goes through: refused")
check("CONF", readf(work .. "/ln/later.conf"), "link a later source goes through: right content pasted")
check(true, sh("test -L " .. q(work .. "/ln/app.conf")), "link a later source goes through: link kept")

-- 27) a clipboard entry with no name to paste ("file:///", ".../.") is reported, not dropped silently
msg = paste(work .. "/b", { "/", work .. "/a/." })
check(true, msg:find("Failed to paste", 1, true) ~= nil, "no name: reported")

-- 28) a second paste while one runs is refused: it asked about the half-made copy, and "o" moved that away
-- mid-copy. The next one works again, also after a paste that crashed
local PASTE = { args = { action = "paste" } }
notes = {}
M.paste_linux = function()
  M.paste_linux = function() return { "/" }, nil end
  M:entry(PASTE)
  error("crash")
end
pcall(M.entry, M, PASTE)
check("A paste is still running", notes[1], "paste during a paste: refused")
check(true, (notes[2] or ""):find("Paste failed: .*crash") ~= nil, "crashed paste: says so (yazi shows nothing)")
notes = {}
M:entry(PASTE)
check(true, (notes[1] or ""):find("not a file or folder name", 1, true) ~= nil, "after a crashed paste: pastes again")

-- 29) two yazi windows pasting into one folder at the same moment: `during` is what the other one does while this
-- one runs `tool` (a sh script put in front of the real cp, mv or timeout)
sh("mkdir -p " .. q(work .. "/two") .. " " .. q(work .. "/twobin"))
local two = work .. "/two/"
local function meanwhile(tool, during, fn)
  writef(work .. "/twobin/" .. tool, "#!/bin/sh\ncd " .. q(two) .. "\n" .. during .. "\nPATH=/usr/bin:/bin exec " .. tool .. " \"$@\"\n")
  sh("chmod +x " .. q(work .. "/twobin/" .. tool))
  cmd_prefix = "PATH=" .. q(work .. "/twobin") .. ":\"$PATH\" "
  titles = {}
  local shown = fn()
  cmd_prefix = nil
  os.remove(work .. "/twobin/" .. tool)
  return shown
end
local function paste_two(replies)
  return paste(work .. "/two", { work .. "/a/x.txt" }, replies)
end
writef(work .. "/a/x.txt", "NEW")

-- a file it makes under the same name is not written over: the question comes then, and both can stay
msg = meanwhile("cp", "echo THEIRS >x.txt", function() return paste_two({ "r" }) end)
check("THEIRS\n", readf(two .. "x.txt"), "name taken during the copy: their file kept")
check("NEW", readf(two .. "x (1).txt"), "name taken during the copy: ours pasted beside it")
check("(o)verwrite (r)ename (s)kip: x.txt exists", table.concat(titles, "|"), "name taken during the copy: asked then, once")
check("Pasted 1 file(s)", msg, "name taken during the copy: no error")
check("x (1).txt x.txt ", ls(two), "name taken during the copy: nothing else left")
-- nor removed as our leftover when our copy fails
msg = meanwhile("cp", "echo 'cp: disk full' >&2; exit 1", function() return paste(work .. "/two", { work .. "/a/y.txt" }) end)
check("x (1).txt x.txt ", ls(two), "failed copy: nothing left")
msg = meanwhile("cp", "echo THEIRS >y.txt; echo 'cp: disk full' >&2; exit 1", function() return paste(work .. "/two", { work .. "/a/y.txt" }) end)
check("THEIRS\n", readf(two .. "y.txt"), "name taken during a copy that fails: their file kept")
check(true, msg:find("disk full", 1, true) ~= nil, "name taken during a copy that fails: error shown")
-- the same for the number a rename picked: the next one is taken, unasked
msg = meanwhile("cp", "[ -e 'x (2).txt' ] || echo THEIRS >'x (2).txt'", function() return paste_two({ "r" }) end)
check("THEIRS\n NEW", tostring(readf(two .. "x (2).txt")) .. " " .. tostring(readf(two .. "x (3).txt")), "new name taken during the copy: both kept")
check(1, #titles, "new name taken during the copy: asked once")
-- a name that is taken every time ends as an error, not as copying for ever
msg = meanwhile("cp", "for t; do :; done; echo THEIRS >\"${t%.yazi-paste-*}\"", function() return paste_two({ "r" }) end)
check(true, msg:find("x.txt: another file took the name meanwhile", 1, true) ~= nil, "every new name taken: an error in the end")
sh("cd " .. q(two) .. " && rm -f 'x ('[4-9]').txt'")
-- and for a folder: ours is not merged into theirs
sh("mkdir -p " .. q(work .. "/one/proj"))
writef(work .. "/one/proj/a.txt", "NEW")
msg = meanwhile("cp", "mkdir -p proj; echo THEIRS >proj/b.txt", function() return paste(work .. "/two", { work .. "/one/proj" }, { "r" }) end)
check("b.txt |a.txt ", ls(two .. "proj") .. "|" .. ls(two .. "proj (1)"), "folder name taken during the copy: both whole")

-- while it is copied, a file or folder is not under its real name: the other window would ask about the half-made
-- one, and "o" there left a broken folder in its place
meanwhile("cp", "PATH=/usr/bin:/bin cp \"$@\"; ls >../two.ls; exit 0", function() return paste(work .. "/two", { work .. "/a/z.txt" }) end)
check(nil, ("\n" .. tostring(readf(work .. "/two.ls"))):find("\nz.txt\n", 1, true), "half-made copy: not under the real name")
check("NEWZ", readf(two .. "z.txt"), "whole copy: under the real name")

-- the backup's name taken by the other window's backup (of the same file, a moment before): not replaced either,
-- or the only copy of the original was gone for good
writef(two .. "x.txt", "OLD")
meanwhile("mv", "[ -e ../two.ls2 ] || { echo THEIRS >x.txt.yazi-overwrite-bak; : >../two.ls2; }", function() return paste_two({ "o", "o" }) end)
check("THEIRS\n", readf(two .. "x.txt.yazi-overwrite-bak"), "backup's name taken meanwhile: their backup kept")
check("NEW", readf(two .. "x.txt"), "backup's name taken meanwhile: overwritten")
os.remove(two .. "x.txt.yazi-overwrite-bak")

-- a clipboard image is not written over a file made meanwhile either
msg = meanwhile("timeout", "[ -e pic.png ] || echo THEIRS >pic.png; printf IMG; exit 0", function()
  notes, answers = {}, { "pic.png", "r" }
  local real_detect = M.detect_clipboard_image
  M.detect_clipboard_image = function()
    return "wayland", "image/png", "png"
  end
  M:paste_image(work .. "/two")
  M.detect_clipboard_image = real_detect
  return table.concat(notes, " | ")
end)
check("THEIRS\n IMG", tostring(readf(two .. "pic.png")) .. " " .. tostring(readf(two .. "pic (1).png")), "image name taken meanwhile: both kept")
check("Saved image: pic (1).png", msg, "image name taken meanwhile: says the name it got")

-- 30) an overwrite leaves the old file under its own name until the new one is copied whole: yazi quitting in the
-- middle (or a closed terminal) left it only as x.txt.yazi-overwrite-bak, with nobody told
sh("mkdir -p " .. q(work .. "/quit"))
local quit = work .. "/quit/"
two = quit -- where `during` runs
writef(quit .. "x.txt", "OLD")
meanwhile("cp", "PATH=/usr/bin:/bin cp \"$@\"; cat x.txt >../quit.old; exit 0", function() return paste(work .. "/quit", { work .. "/a/x.txt" }, { "o" }) end)
check("OLD NEW", tostring(readf(work .. "/quit.old")) .. " " .. readf(quit .. "x.txt"), "overwrite: the old file keeps its name until the copy is whole")
check("x.txt ", ls(quit), "overwrite: nothing else left")

-- yazi gone before the copy is whole: the old file stays, as nobody could be told where it went; the copy goes.
-- Without an old file the copy is finished. `$PPID` of the script is yazi: here a shell that ends first
local function until_done() -- 3 s at most
  sh("cd " .. q(quit) .. "; for i in $(seq 30); do ls | grep -q yazi- || break; sleep 0.1; done")
end
local function quit_during(dest, backup)
  meanwhile("cp", "PATH=/usr/bin:/bin cp \"$@\"; sleep 0.4; exit 0", function()
    cmd_prefix = cmd_prefix .. "sh -c '\"$@\" & sleep 0.2' sh "
    M:copy_path(work .. "/a/x.txt", dest, backup)
  end)
  until_done()
end
writef(quit .. "x.txt", "OLD")
quit_during(quit .. "x.txt", quit .. "x.txt.yazi-overwrite-bak")
check("OLD", readf(quit .. "x.txt"), "quit during an overwrite: old file still there")
check("x.txt ", ls(quit), "quit during an overwrite: no backup, no half-made copy")
quit_during(quit .. "new.txt")
check("NEW", readf(quit .. "new.txt"), "quit during a copy with nothing to replace: finished")

-- a closed terminal (SIGHUP to yazi and all it runs, here a process group of its own) ends neither the copy nor the
-- shell halfway; at a logout (SIGTERM) what was copied is removed
local function in_group(tool, during, name, replies)
  meanwhile(tool, during, function()
    cmd_prefix = cmd_prefix .. "setsid -w "
    paste(work .. "/quit", { name }, replies)
    until_done()
  end)
end
in_group("cp", "kill -HUP 0", work .. "/a/y.txt")
check("NEWY", readf(quit .. "y.txt"), "terminal closed during a copy: finished")
in_group("cp", "PATH=/usr/bin:/bin cp \"$@\"; kill -TERM 0", work .. "/a/z.txt")
check("new.txt x.txt y.txt ", ls(quit), "logout during a copy: nothing half-made left")

-- what a killed paste left under the very name this one uses (the shell's number can come again) is not copied into
sh("cd " .. q(quit) .. " && n=$(sh -c 'echo $$') && mkdir $(seq -f 'd.yazi-paste-%.0f' $n $((n + 2000)))")
sh("mkdir -p " .. q(work .. "/one/d"))
writef(work .. "/one/d/a.txt", "NEW")
paste(work .. "/quit", { work .. "/one/d" })
check("a.txt ", ls(quit .. "d"), "leftover of a killed paste under the same name: left alone")
sh("cd " .. q(quit) .. " && rm d/a.txt && rmdir d d.yazi-paste-*")

-- a failed copy leaves the old file alone, whatever it was: nothing to put back
sh("mkdir -p " .. q(quit .. "proj"))
writef(quit .. "proj/old.txt", "OLD")
msg = meanwhile("cp", "echo 'cp: disk full' >&2; exit 1", function() return paste(work .. "/quit", { work .. "/src/proj" }, { "o" }) end)
check("old.txt ", ls(quit .. "proj"), "failed folder overwrite: old folder untouched")
check("new.txt proj x.txt y.txt ", ls(quit), "failed folder overwrite: nothing else left")
check(true, msg:find("disk full", 1, true) ~= nil, "failed folder overwrite: error shown")

-- the old file gone by the time the copy is whole (deleted meanwhile): pasted, with nothing replaced to record
writef(quit .. "x.txt", "OLD")
msg = meanwhile("cp", "rm x.txt", function() return paste(work .. "/quit", { work .. "/a/x.txt" }, { "o" }) end)
check("Pasted 1 file(s)", msg, "old file deleted during the copy: pasted")
check(nil, emits[#emits]:find("--replaced", 1, true), "old file deleted during the copy: nothing recorded as replaced")

-- the new one can't get its name after all: the old one is put back
msg = meanwhile("mv", "case \"$*\" in *yazi-paste*) echo 'mv: no way' >&2; exit 1;; esac", function() return paste(work .. "/quit", { work .. "/src/proj" }, { "o" }) end)
check("old.txt ", ls(quit .. "proj"), "failed last rename: old folder put back")
check("new.txt proj x.txt y.txt ", ls(quit), "failed last rename: nothing else left")
check(true, msg:find("proj: mv: no way", 1, true) ~= nil, "failed last rename: error shown")

-- 21) a file someone makes at dest between moving the old one aside and naming the new one is replaced by neither:
-- the old one stays aside, and the message says where
writef(quit .. "x.txt", "OLD")
local AFTER_FIRST = "PATH=/usr/bin:/bin mv \"$@\"; [ -e x.txt ] || echo THEIRS >x.txt; exit 0"
msg = meanwhile("mv", AFTER_FIRST, function() return paste(work .. "/quit", { work .. "/a/x.txt" }, { "o" }) end)
check("THEIRS\n", readf(quit .. "x.txt"), "restore race: their file kept")
check("OLD", readf(quit .. "x.txt.yazi-overwrite-bak"), "restore race: original kept aside")
check(true, msg:find("original left at " .. quit .. "x.txt.yazi-overwrite-bak", 1, true) ~= nil, "restore race: says where the original is")
check("new.txt proj x.txt x.txt.yazi-overwrite-bak y.txt ", ls(quit), "restore race: no half-made copy left")
os.remove(quit .. "x.txt.yazi-overwrite-bak")

-- a closed terminal or a logout between the two renames of an overwrite doesn't stop it there
local RENAMED = "PATH=/usr/bin:/bin mv \"$@\"; kill -HUP 0; kill -TERM 0; exit 0"
writef(quit .. "x.txt", "SWAPPED")
in_group("mv", RENAMED, work .. "/a/x.txt", { "o" })
check("NEW", readf(quit .. "x.txt"), "terminal closed during the swap: overwritten")
check("SWAPPED", readf(work .. "/.trash/x.txt.yazi-overwrite-bak"), "terminal closed during the swap: old file in the trash")
check("new.txt proj x.txt y.txt ", ls(quit), "terminal closed during the swap: nothing else left")

-- the look whether something still to paste is behind a folder (it is moved aside for an instant): stopped there, it
-- still puts the folder back
in_group("mv", RENAMED, work .. "/src/proj", { "o" })
check("old.txt ", ls(quit .. "proj"), "terminal closed while a folder is aside: put back")
check("new.txt proj x.txt y.txt ", ls(quit), "terminal closed while a folder is aside: nothing else left")

-- yazi also kills (-9) the shell it started when its terminal closes (here that leads the process group): what runs
-- goes on, or a folder stayed aside after that look, and a finished copy under its temp name
local KILL = "sleep 0.1; kill -9 $(ps -o pgid= -p $$) 2>/dev/null; sleep 0.1; "
in_group("cp", "PATH=/usr/bin:/bin cp \"$@\"; " .. KILL .. "exit 0", work .. "/a/z.txt")
check("new.txt proj x.txt y.txt z.txt ", ls(quit), "yazi kills its shell during a copy: finished")
in_group("mv", "PATH=/usr/bin:/bin mv \"$@\"; " .. KILL .. "exit 0", work .. "/src/proj", { "o" })
check("old.txt ", ls(quit .. "proj"), "yazi kills its shell while a folder is aside: put back")
check("new.txt proj x.txt y.txt z.txt ", ls(quit), "yazi kills its shell while a folder is aside: nothing else left")

-- without action-history installed, a paste records nothing (emitting to it would pop "Plugin load failed")
os.remove(work .. "/yazi-config/plugins/action-history.yazi/main.lua")
local before = #emits
writef(work .. "/a/solo.txt", "S")
paste(work .. "/b", { work .. "/a/solo.txt" }, {})
check("S", readf(work .. "/b/solo.txt"), "no action-history: pasted")
check(before, #emits, "no action-history: nothing recorded")

sh("rm -rf " .. q(work))
if fails == 0 then
  print("ok: yazi sys-clipboard")
else
  os.exit(1)
end
