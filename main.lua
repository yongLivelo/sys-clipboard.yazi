--- @since 25.12.29

---@class ClipboardJobArgs
---@field action string

---@class ClipboardJob
---@field args ClipboardJobArgs

---@class ClipboardRunCommandOpts
---@field capture_output? boolean
---@field input? string sent to stdin (only with capture_output = false)
---@field stdout? Stdio
---@field stderr? Stdio
---@field allow_failure? boolean

---@alias ClipboardDisplayServer "x11"|"wayland"|"unknown"
---@alias ClipboardConflictChoice "overwrite"|"rename"|"skip"

---@param state table
---@return string[]
local get_yanked_paths = ya.sync(function(state)
	local paths = {}
	for _, v in pairs(cx.yanked) do
		local url = v.url or v
		local spec = url.spec or url
		ya.dbg("Clipboard", "check yanked", {
			path = tostring(url.path),
			is_regular = spec.is_regular,
			is_search = spec.is_search,
			has_spec = not not url.spec,
		})
		if spec.is_regular or spec.is_search then
			table.insert(paths, tostring(url.path))
		end
	end
	return paths
end)

-- The folder to paste into: a search view's folder as its plain path ("search://..." isn't one);
-- nil for a remote folder (sftp://...), whose path isn't on this machine.
---@param state table
---@return string?
local get_cwd = ya.sync(function(state)
	local url = cx.active.current.cwd
	local spec = url.spec or url
	if spec.is_regular or spec.is_search then
		return tostring(url.path)
	end
end)

-- Set whether a paste is running, and return whether one already was: in one step, as yazi can run
-- two pastes at once and the second would move the first one's half-made copy away.
---@param state table
---@param pasting boolean
---@return boolean?
local set_pasting = ya.sync(function(state, pasting)
	local was = state.pasting
	state.pasting = pasting
	return was
end)

local M = {}

-- yazi shows nothing at all for text that isn't valid UTF-8, which a file name may not be
---@param s string
---@return string
local function shown(s)
	return utf8.len(s) and s or (s:gsub("[\x80-\xff]", "?"))
end

-- The clipboard commands of each display server: copy (sh, file URIs on stdin), paste of file URIs,
-- the list of offered types, and an image of type "$1" to stdout. Reads go through `timeout`: they
-- wait for the app that owns the clipboard, forever if it hangs (exit 124 when cut off).
local BACKENDS = {
	wayland = {
		copy = "wl-copy -t text/uri-list",
		paste = { "timeout", { "5", "wl-paste", "-t", "text/uri-list" } },
		types = { "timeout", { "5", "wl-paste", "--list-types" } },
		image = [[timeout 30 wl-paste -t "$1"]],
	},
	x11 = {
		copy = "xclip -i -selection clipboard -t text/uri-list",
		paste = { "timeout", { "5", "xclip", "-o", "-selection", "clipboard", "-t", "text/uri-list" } },
		types = { "timeout", { "5", "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" } },
		image = [[timeout 30 xclip -o -selection clipboard -t "$1"]],
	},
}
local NO_ANSWER = "the clipboard didn't answer (the app holding it may be frozen)"
-- what a write says when another file (from a second yazi window, say) took its name: the paste then asks about that one
local TAKEN = "another file took the name meanwhile"
local TRIES = 5 -- then that is an error: never copy the same file for ever
local KEPT = "couldn't trash the replaced file, kept it at "

---@param job ClipboardJob
---@return nil
function M:entry(job)
	ya.dbg("Clipboard", "args", job.args)

	if job.args.action == "copy" then
		return self:copy()
	elseif job.args.action == "paste" then
		if set_pasting(true) then
			return self:notify_warn("A paste is still running")
		end
		local ok, err = pcall(self.paste, self) -- a crash must not block every later paste
		set_pasting(false)
		if not ok then -- yazi itself shows nothing, only a failed task in its list
			self:notify_error("Paste failed: " .. tostring(err))
		end
	else
		return self:notify_error("Unknown action: " .. tostring(job.args.action))
	end
end

---@return nil
-- Linux only (Wayland or X11); upstream's macOS and Windows paths were dropped from this copy.
function M:copy()
	local display_server = self:linux_display_server()
	ya.dbg("Clipboard", "display_server", display_server)

	local backend = BACKENDS[display_server]
	if not backend then
		return ya.dbg("Clipboard", "Unknown display server detected") -- no clipboard to copy to
	end

	local paths = get_yanked_paths()
	ya.dbg("Clipboard", "files", paths)
	if #paths == 0 then
		return self:notify_error("No files to copy")
	end

	local uris = {}
	for _, p in ipairs(paths) do
		table.insert(uris, self:path_to_file_uri(p) .. "\r\n")
	end

	-- wl-copy and xclip both fork to the background holding stdout/stderr open, so output() (which
	-- pipes them) would block until another app takes the clipboard; spawn()/wait() with NULL instead.
	-- The list goes through stdin: thousands of files don't fit in a command's arguments (2 MB).
	local _, err = self:run_command("sh", { "-c", backend.copy }, {
		capture_output = false,
		input = table.concat(uris),
		stdout = Command.NULL,
		stderr = Command.NULL,
	})
	if err and err:find("code 12[67]$") then -- the shell couldn't run the clipboard tool
		err = "Run command failed: " .. backend.copy:match("^%S+") .. " not found"
	end
	if err then
		return self:notify_error(err)
	end
end

---@return ClipboardDisplayServer
function M:linux_display_server()
	local xdg_session_type = os.getenv("XDG_SESSION_TYPE")
	if xdg_session_type == "wayland" or xdg_session_type == "x11" then
		return xdg_session_type
	end
	if os.getenv("WAYLAND_DISPLAY") then
		return "wayland"
	end
	if os.getenv("DISPLAY") then
		return "x11"
	end

	return "unknown"
end

---@param program string
---@param args? string|string[]
---@param opts? ClipboardRunCommandOpts
---@return Output? output
---@return string? err
function M:run_command(program, args, opts)
	opts = opts or {}
	local cmd = Command(program)
	if args then
		cmd = cmd:arg(args)
	end

	local output, err
	if opts.capture_output == false then
		if opts.input then
			cmd = cmd:stdin(Command.PIPED)
		end
		if opts.stdout then
			cmd = cmd:stdout(opts.stdout)
		end
		if opts.stderr then
			cmd = cmd:stderr(opts.stderr)
		end

		local child
		child, err = cmd:spawn()
		if not err then
			local status, input_err
			if opts.input then
				local ok
				ok, input_err = child:write_all(opts.input)
				if ok then
					_, input_err = child:flush()
				end
			end
			status, err = child:wait() -- closes stdin first
			if not err and status.success then -- otherwise the exit code says more than the broken pipe
				err = input_err
			end
			if not err then
				output = { status = status, stdout = "", stderr = "" }
			end
		end
	else
		output, err = cmd:output()
	end

	if err then
		ya.err("Clipboard", program .. " failed", err)
		return nil, "Run command failed: " .. tostring(err)
	end

	local status = output and output.status
	if status and status.success then
		return output, nil
	end
	if opts.allow_failure then
		return output, nil
	end
	local why = output and output.stderr:gsub("%s+$", "") or ""
	if output then
		ya.err("Clipboard", program .. " failed", status and status.code, output.stdout, why)
	end
	return nil,
		"Run command failed: "
			.. program
			.. " exited with code "
			.. tostring(status and status.code)
			.. (why ~= "" and ": " .. why or "")
end

---@return nil
function M:paste()
	local cwd = get_cwd()
	if not cwd then
		return self:notify_error("Can't paste here: not a local folder")
	end
	local paths, err, others = self:paste_linux()
	if err == "Unknown display server" then
		return -- no clipboard to paste from
	end
	if err then
		return self:notify_error("Paste failed: " .. err)
	end
	local errors = {}
	for _, uri in ipairs(others or {}) do
		table.insert(errors, uri .. ": not a local file")
	end
	-- a browser can offer an image together with its web address: the image is meant
	if not paths or #paths == 0 and (#errors == 0 or self:detect_clipboard_image()) then
		return self:paste_image(cwd)
	end

	ya.dbg("Clipboard", "paste paths", paths)

	local cwd_url = Url(cwd)
	local copied = 0
	local skipped = 0
	local created_paths = {}
	local kept = {} -- pasted fine, but the replaced file couldn't go to the trash
	local replaced = {} -- overwritten originals now in the trash, so undo can put them back
	local backups = {} -- their names, not to be used twice: one in the trash is free here, but undo finds it by that name
	local apply_all = nil
	-- dests made by this paste, and its sources: neither is ever replaced (a source overwritten by an
	-- earlier item would go to the trash before its own turn)
	local pasted = {}
	-- what must stay reachable for the items still to paste, as path -> last item that needs it: a
	-- file's parent folder, shared by its neighbours (looking up every item for every overwritten folder
	-- took minutes), and a symlink itself, which can lead anywhere
	local needed = {}
	local sources = {}
	for i, src in ipairs(paths) do
		local source = src:gsub("/+$", "")
		pasted[source] = true
		sources[i] = source
		local cha = fs.cha(Url(source))
		if cha then
			needed[cha.is_link and source or source:match("^.*/")] = i
		end
	end
	-- each source itself and, for a link, what it points to; once: reading them for every taken name took minutes
	local source_ids = self:file_ids(sources)
	for id in pairs(self:file_ids(sources, true)) do
		source_ids[id] = true
	end
	local fresh = {} -- copies made here whose ids aren't in source_ids yet
	for i, src in ipairs(paths) do
		-- a folder can come as ".../dir/": drop the slash before taking the name
		local source = src:gsub("/+$", "")
		local name = source:match("[^/]+$")
		if not name or name == "." or name == ".." then
			table.insert(errors, src .. ": not a file or folder name")
		else
			local dest_url = cwd_url:join(name)
			local choice, tries = nil, 0
			::again::
			tries = tries + 1
			local dest = tostring(dest_url)

			local existing = fs.cha(dest_url)
			local backup = nil
			if existing then -- on a drive that ignores case it can be a copy made here: "README.md" after "Readme.md"
				for id in pairs(self:file_ids(fresh)) do
					source_ids[id] = true
				end
				fresh = {}
			end
			if self:is_dir(source) and self:is_inside(cwd, source) then
				-- inside itself: the copy would land inside the folder being copied (resolved: a symlinked
				-- subfolder pointing elsewhere is not inside it)
				table.insert(errors, name .. ": can't paste a folder into itself")
				goto continue
			elseif dest == source or (existing and (pasted[dest] or source_ids[next(self:file_ids({ dest }))])) then
				-- pasted where it came from (also through a symlinked folder), onto another source of this
				-- paste however written, or onto a copy this paste just made: keep both, as "name (1)"
				-- (overwrite would move the source or that copy away). A link here to a source isn't that source:
				-- overwriting moves only the link
				dest = self:unique_name(cwd_url, name, self:is_dir(source))
			elseif existing then
				choice = choice or apply_all
				if not choice then
					choice, apply_all = self:ask_conflict(name, #paths > 1)
				end
				if choice == "skip" then
					skipped = skipped + 1
					goto continue
				elseif choice == "rename" then
					dest = self:unique_name(cwd_url, name, self:is_dir(source))
				elseif choice == "overwrite" then
					backup = self:backup_name(dest, backups)
					if existing.is_link or existing.is_dir then -- only these can lead to something still to paste
						local wanted = {} -- by this item or later ones (earlier ones are already copied), and there now
						for path, last in pairs(needed) do
							if last >= i and fs.cha(Url(path), true) then
								table.insert(wanted, path)
							end
						end
						local why = self:cannot_replace(dest, backup, wanted)
						if why then
							table.insert(errors, name .. ": " .. why)
							goto continue
						end
					end
				end
			end

			local ok, copy_err, old = self:copy_path(src, dest, backup)
			if copy_err == TAKEN and tries < TRIES then
				goto again
			elseif ok then
				copied = copied + 1
				pasted[dest] = true
				table.insert(created_paths, dest)
				table.insert(fresh, dest)
				if old == "kept" then
					table.insert(kept, name .. ": " .. KEPT .. backup)
				elseif old == "trashed" then
					backups[backup] = true
					table.insert(replaced, dest .. "\t" .. backup)
				end
			else
				ya.err("Clipboard", "copy failed", src, copy_err)
				table.insert(errors, name .. ": " .. copy_err)
			end
			::continue::
		end
	end

	if #created_paths > 0 then
		self:record_paste(created_paths, replaced)
	end

	if copied > 0 or skipped > 0 then
		local parts = {}
		if copied > 0 then
			table.insert(parts, "Pasted " .. copied .. " file(s)")
		end
		if skipped > 0 then
			table.insert(parts, "Skipped " .. skipped .. " file(s)")
		end
		ya.notify({
			title = "Clipboard",
			content = table.concat(parts, ", "),
			timeout = 3,
			level = "info",
		})
	end
	if #kept > 0 then
		self:notify_warn(table.concat(kept, "\n"))
	end
	if #errors > 0 then
		self:notify_error("Failed to paste " .. #errors .. " item(s):\n" .. table.concat(errors, "\n"))
	end
end

local CHOICES = { o = "overwrite", r = "rename", s = "skip" }

---@param name string
---@param multiple boolean
---@return ClipboardConflictChoice choice
---@return ClipboardConflictChoice? apply_all
function M:ask_conflict(name, multiple)
	-- the choices first: the terminal's edge cuts off a long name, and a box showing only a name looks like
	-- a prompt for a new one
	local label = shown(name)
	if utf8.len(label) > 36 then -- keep its end: names alike at the start would ask the same question
		label = label:sub(1, utf8.offset(label, 11) - 1) .. "…" .. label:sub((utf8.offset(label, -25)))
	end
	local prompt = "(o)verwrite (r)ename (s)kip"
		.. (multiple and " (O/R/S=all)" or "")
		.. ": "
		.. label
		.. " exists"
	local value, event = ya.input({
		title = prompt,
		pos = { "center", w = #prompt + 4 },
	})
	local typed = event == 1 and value or ""
	local choice = CHOICES[typed:sub(1, 1):lower()]
	-- only the letter or the whole word: a file name typed here ("other.pdf") doesn't mean overwrite
	if not choice or (#typed > 1 and typed:lower() ~= choice) then
		return "skip", nil
	end
	-- a capital with one file still means that choice, not skip
	return choice, multiple and typed:find("^%u") and choice or nil
end

---@param path string
---@return boolean
function M:is_dir(path)
	local cha = fs.cha(Url(path), true) -- follow: a yanked symlink to a folder pastes as a folder
	return cha ~= nil and cha.is_dir
end

-- The files and folders at `paths` (missing ones left out) as a set of "device:inode": the same one
-- has the same id through a symlinked folder or written as "dir//name". A symlink is itself unless `follow`.
---@param paths string[]
---@param follow? boolean
---@return table<string, true>
function M:file_ids(paths, follow)
	local ids = {}
	for first = 1, #paths, 400 do -- thousands of files don't fit in a command's arguments (2 MB)
		local args = { follow and "-Lc" or "-c", "%d:%i", "--" }
		table.move(paths, first, math.min(first + 399, #paths), #args + 1, args)
		local out = Command("stat"):arg(args):output() -- fails when any is missing, but prints the others
		for id in (out and out.stdout or ""):gmatch("[^\n]+") do
			ids[id] = true
		end
	end
	return ids
end

-- True when `path` is `folder` or inside it, with symlinks resolved (a yanked link to a folder is
-- copied as that folder, and the cwd may be reached through a symlinked folder).
---@param path string
---@param folder string
---@return boolean
function M:is_inside(path, folder)
	local out = Command("sh")
		:arg({
			"-c",
			'p=$(realpath -e -- "$1") && f=$(realpath -e -- "$2") && case "$p/" in "${f%/}/"*) exit 0;; esac; exit 1', -- ${f%/}: "/" itself holds everything
			"sh",
			path,
			folder,
		})
		:output()
	return out ~= nil and out.status ~= nil and out.status.success
end

---@param cwd_url Url
---@param name string
---@param is_dir? boolean a folder keeps its whole name: "my.dir (1)", not "my (1).dir"
---@return string
function M:unique_name(cwd_url, name, is_dir)
	local base, ext = nil, nil
	if not is_dir then
		base, ext = name:match("^(.+)(%.[^.]+)$")
	end
	if not base then
		base = name
		ext = ""
	end
	local i = 1
	while true do
		local candidate = base .. " (" .. i .. ")" .. ext
		local candidate_url = cwd_url:join(candidate)
		if not fs.cha(candidate_url) then
			return tostring(candidate_url)
		end
		i = i + 1
	end
end

-- A name in the folder of `path`: its own, cut to at most `len` bytes between two characters (undo needs valid
-- UTF-8), and `suffix`. A name holds 255 bytes, 245 in the trash (it adds ".trashinfo").
---@param path string
---@param len integer
---@param suffix string
---@return string
local function beside(path, len, suffix)
	local dir, name = path:match("^(.*/)(.*)$")
	len = math.min(#name, len)
	while len > 0 and len < #name and name:find("^[\x80-\xbf]", len + 1) do
		len = len - 1
	end
	return dir .. name:sub(1, len) .. suffix
end

-- Where the file an overwrite replaces is moved: a free name beside it, and none of `used` (two long names can be
-- cut to the same one).
---@param dest string
---@param used? table<string, true>
---@return string
function M:backup_name(dest, used)
	local base = beside(dest, 220, ".yazi-overwrite-bak")
	local backup = base
	local n = 0
	while used and used[backup] or fs.cha(Url(backup)) do
		n = n + 1
		backup = base .. "-" .. tostring(n)
	end
	return backup
end

-- Shell functions: is anything at this path (also a broken link)? And a rename that never replaces anything: mv -n -T
-- looks and renames in one step, so another window can't get in between. It exits 0 or 1 when it skips, by version,
-- but -v prints only what it did move.
local MOVE = [[
there() { [ -e "$1" ] || [ -L "$1" ]; }
move() { moved=$(mv -v -n -T -- "$1" "$2") && [ -n "$moved" ]; }
]]

-- Run a script in a child of the shell yazi starts: that shell yazi kills (-9) when its terminal closes, wherever it
-- is. The child also ignores the terminal's own signal (HUP), so it gets to its end; $PPID stays yazi. `&` and wait
-- make sure of the child: some shells run a last ( ) themselves.
---@param script string
---@return string
local function to_the_end(script)
	return "trap '' HUP\n(\n" .. MOVE .. script .. "\n) & wait $!"
end

-- "$1" goes to "$2" for an instant, to see which of the other paths are gone without it, and always comes back
local CAN_REPLACE = to_the_end([[
trap '' TERM
to=$1 old=$2 why=
shift 2
move "$to" "$old" || exit 1
what='a link that a pasted item goes through'
[ -d "$old" ] && what='a folder with something inside it'
for p; do [ -e "$p" ] || why="can't replace $what"; done
move "$old" "$to" || why="${why:-]]
	.. TAKEN
	.. [[} (original left at $old)"
[ -z "$why" ] || { printf '%s\n' "$why" >&2; exit 1; }]])

-- Would replacing the folder or link `dest` take away one of `wanted`, however those are written or linked? The copy
-- would then read it from the new dest, and trash it.
---@param dest string
---@param aside string
---@param wanted string[]
---@return string? why
function M:cannot_replace(dest, aside, wanted)
	for first = 1, #wanted, 400 do -- as in file_ids
		local args = { "-c", CAN_REPLACE, "sh", dest, aside }
		table.move(wanted, first, math.min(first + 399, #wanted), #args + 1, args)
		local out, err = Command("sh"):arg(args):output()
		if not out or not out.status.success then
			local why = out and out.stderr:gsub("%s+$", "") or tostring(err)
			return why ~= "" and why or "move failed"
		end
	end
end

-- Shell code around the command that writes a new file or folder "$2". It writes to "$t", a name of its own beside
-- "$2" ("$3" and the shell's number, which no other running shell has), and that gets the real name only when it is
-- whole and the name still free. So another window (or program) never sees half a copy under a real name, and what
-- it makes there itself is not written over, nor removed as our leftover.
local WRITE_NEW = [[
t=$3$$
fail() { chmod -R u+rwX -- "$t" 2>/dev/null; rm -rf -- "$t"; [ -z "$1" ] || printf '%s\n' "$1" >&2; exit "${2:-1}"; }
while there "$t"; do t=$t-; done
trap fail TERM
]]
-- The file an overwrite replaces ("$4" says where it goes, "" when there is none) keeps its name until here, and is
-- under no name but "$4" only for the instant between two renames, which nothing short of a kill -9 stops. If yazi has
-- quit meanwhile (it doesn't wait long for a paste), nobody can be told where that file went: it stays, the copy goes.
-- Prints "trashed" or "kept" for the replaced file.
local PLACE = [[

old=$4 why=
there "$2" || old=
if [ -n "$old" ]; then
	kill -0 $PPID 2>/dev/null || fail
	trap '' TERM
	move "$2" "$old" || { there "$old" && fail ']] .. TAKEN .. [['; fail; }
fi
if move "$t" "$2"; then
	[ -z "$old" ] || { gio trash -- "$old" && echo trashed || echo kept; }
	exit 0
fi
there "$2" && why=']] .. TAKEN .. [['
[ -z "$old" ] || move "$old" "$2" || why="$why (original left at $old)"
fail "$why"]]

-- cp -a copies symlinks inside a folder as links (never follows one into a loop or a huge tree) and
-- keeps permissions and times; -H follows the yanked path itself, so a yanked symlink (stow's are
-- relative, ../../dotfiles/...) is copied as what it points to, not as a link that points nowhere
-- from its new folder. A copy that fails partway removes its partial result (chmod first: rm can't empty
-- a read-only folder). cp also fails (exit 1) when all it couldn't do is store permissions, times
-- or owners, as ACLs on a drive without them: that copy is complete and kept. C.UTF-8: errors in English
-- to tell them apart, accented names still readable.
local COPY = to_the_end(WRITE_NEW .. [[
e=$(LC_ALL=C.UTF-8 cp -a -H -- "$1" "$t" 2>&1) ||
{ [ $? = 1 ] && [ -z "$(printf '%s\n' "$e" | grep -Ev '^cp: (preserving|failed to preserve) ')" ] && [ -n "$e" ]; } || fail "$e"]] .. PLACE)
-- the start of those temp names: cut to 100 bytes, as some encrypted drives take names of 143 at most
local PART = ".yazi-paste-"

---@param src string
---@param dest string
---@param backup? string where a file at dest goes; without it, one there is never replaced
---@return boolean ok
---@return string? err
---@return string? old what became of that file: "trashed", or "kept" at `backup`
function M:copy_path(src, dest, backup)
	local out, err = Command("sh"):arg({ "-c", COPY, "sh", src, dest, beside(dest, 100, PART), backup or "" }):output()
	if err then
		return false, tostring(err)
	end
	if out.status.success then
		return true, nil, out.stdout:match("%a+")
	end
	local detail = (out.stderr or ""):gsub("%s+$", "")
	if detail:find(TAKEN .. "$") then
		return false, TAKEN
	end
	return false, detail ~= "" and detail or "copy failed"
end

---@return string[]? paths
---@return string? err
---@return string[]? others as in parse_uri_list
function M:paste_linux()
	local backend = BACKENDS[self:linux_display_server()]
	if not backend then
		return nil, "Unknown display server"
	end
	local output, err = self:run_command(backend.paste[1], backend.paste[2], { allow_failure = true })
	if err then
		return nil, err
	end
	if output and output.status.code == 124 then
		return nil, NO_ANSWER
	end
	if output and (output.status.code == 126 or output.status.code == 127) then
		return nil, "Run command failed: " .. backend.paste[2][2] .. " not found or not runnable"
	end
	if not (output and output.status.success) then
		return {}, nil
	end
	local paths, others = self:parse_uri_list(output.stdout)
	return paths, nil, others
end

---@param text? string
---@return string[] paths
---@return string[] others entries that aren't files on this machine (smb://...), as they came
function M:parse_uri_list(text)
	if not text or text == "" then
		return {}, {}
	end
	local f = io.open("/proc/sys/kernel/hostname", "r")
	local hostname = (f and f:read("*l") or ""):lower()
	if f then
		f:close()
	end
	local paths, others = {}, {}
	for line in text:gmatch("[^\r\n]+") do
		if line:sub(1, 1) ~= "#" then
			-- file:///path, file://host/path, or file:/path (no host part, as some apps write it)
			local host, path = "", line:match("^file:(/.*)")
			if path and path:sub(1, 2) == "//" then
				host, path = path:match("^//([^/]*)(/.*)")
			end
			-- a file on another machine (file://otherhost/...) isn't here to copy; host names ignore case
			host = host and host:lower()
			if host ~= "" and host ~= "localhost" and host ~= hostname then
				path = nil
			end
			if path then
				path = path:gsub("%%(%x%x)", function(hex)
					return string.char(tonumber(hex, 16))
				end)
				path = path:gsub("//+", "/") -- yazi takes "dir://f" for an address of its own and fails
				table.insert(paths, path)
			elseif line:find("%g") then -- not a blank line or a stray NUL
				table.insert(others, line)
			end
		end
	end
	return paths, others
end

---@param path string
---@return string
function M:path_to_file_uri(path)
	local encoded = path:gsub("([^A-Za-z0-9/_.~-])", function(c)
		return string.format("%%%02X", string.byte(c))
	end)
	return "file://" .. encoded
end

local IMAGE_MIME_EXTS = {
	{ mime = "image/png", ext = "png" },
	{ mime = "image/jpeg", ext = "jpg" },
	{ mime = "image/jpg", ext = "jpg" },
	{ mime = "image/webp", ext = "webp" },
	{ mime = "image/gif", ext = "gif" },
	{ mime = "image/bmp", ext = "bmp" },
	{ mime = "image/tiff", ext = "tiff" },
}

---@param targets_text string
---@return string? mime
---@return string? ext
function M:match_image_mime(targets_text)
	for _, entry in ipairs(IMAGE_MIME_EXTS) do
		for line in targets_text:gmatch("[^\r\n]+") do
			if line:gsub("^%s+", ""):gsub("%s+$", "") == entry.mime then
				return entry.mime, entry.ext
			end
		end
	end
	return nil, nil
end

---@return string? backend
---@return string? mime
---@return string? ext
function M:detect_clipboard_image()
	local ds = self:linux_display_server()
	local backend = BACKENDS[ds]
	if backend then
		local out = self:run_command(backend.types[1], backend.types[2], { allow_failure = true })
		if out and out.status and out.status.success then
			local mime, ext = self:match_image_mime(out.stdout or "")
			if mime then
				return ds, mime, ext
			end
		end
	end
	return nil, nil, nil
end

-- `backup` and the results are as in copy_path
---@param backend string
---@param mime string
---@param dest string
---@param backup? string
---@return boolean ok
---@return string? err
---@return string? old
function M:save_clipboard_image(backend, mime, dest, backup)
	-- -s: a read that sends nothing but exits 0 is a failure too, not an empty image
	-- exit with the read's own code: 124 means `timeout` cut off a frozen clipboard app
	local cmd_str = to_the_end(WRITE_NEW .. BACKENDS[backend].image .. [[ > "$t" && [ -s "$t" ] || fail '' $?]] .. PLACE)
	local out, err = self:run_command("sh", { "-c", cmd_str, "sh", mime, dest, beside(dest, 100, PART), backup or "" })
	if err and err:find("exited with code 124%f[%D]") then
		err = NO_ANSWER
	elseif err and err:find(TAKEN .. "$") then
		err = TAKEN
	end
	return err == nil, err, out and out.stdout:match("%a+")
end

---@param cwd string
---@return nil
function M:paste_image(cwd)
	local backend, mime, ext = self:detect_clipboard_image()
	if not backend then
		return self:notify_error("No files or image in clipboard")
	end

	local default_name = os.date("clipboard_%Y%m%d_%H%M%S") .. "." .. ext
	local value, event = ya.input({
		title = "Save clipboard image as:",
		value = default_name,
		pos = { "center", w = 50 },
	})
	if event ~= 1 then
		return
	end
	local filename = (value and value ~= "") and value or default_name
	if not filename:match("%.[^./\\]+$") then
		filename = filename .. "." .. ext
	end

	local cwd_url = Url(cwd)
	local dest_url = cwd_url:join(filename)
	local choice, tries = nil, 0
	::again::
	tries = tries + 1
	local dest = tostring(dest_url)

	local backup = nil
	if fs.cha(dest_url) then
		choice = choice or self:ask_conflict(filename, false)
		if choice == "skip" then
			return
		elseif choice == "rename" then
			dest = self:unique_name(cwd_url, filename)
		elseif choice == "overwrite" then
			backup = self:backup_name(dest)
		end
	end

	local ok, err, old = self:save_clipboard_image(backend, mime, dest, backup)
	if err == TAKEN and tries < TRIES then
		goto again
	elseif not ok then
		return self:notify_error("Image paste failed: " .. tostring(err))
	end
	if old == "kept" then
		self:notify_warn(filename .. ": " .. KEPT .. backup)
	end

	self:record_paste({ dest }, old == "trashed" and { dest .. "\t" .. backup } or {})
	ya.notify({
		title = "Clipboard",
		content = "Saved image: " .. (dest:match("[^/\\]+$") or filename),
		timeout = 3,
		level = "info",
	})
end

-- Put the pasted paths on action-history's undo stack. The plugin's own arguments go in one string
-- (as after `--` in keymap.toml); given as separate items they would be options of the `plugin`
-- action itself and never reach action-history. `replaced` lines are "dest<TAB>backup in the trash".
---@param paths string[]
---@param replaced string[]
function M:record_paste(paths, replaced)
	-- action-history is optional: without it, emitting to it pops "Plugin load failed" after every paste
	local home = os.getenv("YAZI_CONFIG_HOME")
	if not home or home == "" then
		local xdg = os.getenv("XDG_CONFIG_HOME")
		home = ((xdg and xdg ~= "") and xdg or (os.getenv("HOME") or "") .. "/.config") .. "/yazi"
	end
	local f = io.open(home .. "/plugins/action-history.yazi/main.lua", "r")
	if not f then
		return
	end
	f:close()
	-- the lists are newline/tab separated: a name holding either would be undone as other paths; and yazi
	-- drops arguments that aren't UTF-8. `replaced` only repeats paths checked here, plus our suffix
	for _, line in ipairs(paths) do
		if line:find("[\r\n\t]") or not utf8.len(line) then
			return self:notify_warn("Not recorded for undo: a name has a line break or tab, or isn't valid UTF-8")
		end
	end
	local args = "--action=record --kind=paste --paths=" .. ya.quote(table.concat(paths, "\n"))
	if #replaced > 0 then
		args = args .. " --replaced=" .. ya.quote(table.concat(replaced, "\n"))
	end
	ya.emit("plugin", { "action-history", args })
end

---@param msg string
---@return nil
function M:notify_error(msg)
	ya.notify({ title = "Clipboard", content = shown(msg), timeout = 6.5, level = "error" })
end

---@param msg string
function M:notify_warn(msg)
	ya.notify({ title = "Clipboard", content = shown(msg), timeout = 6.5, level = "warn" })
end

return M
