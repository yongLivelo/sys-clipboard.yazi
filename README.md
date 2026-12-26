# sys-clipboard.yazi

Synchronize files between the Yazi file manager and your system clipboard. Supports both copy and paste on Linux desktops (this copy dropped upstream's macOS and Windows support).

## Features

- **Copy**: Yank files in Yazi and make them available to other applications via the system clipboard.
- **Paste**: Copy files from the system clipboard into the current Yazi directory, with conflict resolution (overwrite / rename / skip).

## Requirements

| Platform | Copy | Paste |
| -------- | ---- | ----- |
| Linux (X11) | `xclip` | `xclip` |
| Linux (Wayland) | `wl-copy` (`wl-clipboard`) | `wl-paste` (`wl-clipboard`) |

## Installation

A modified copy of [XYenon/clipboard.yazi](https://github.com/XYenon/clipboard.yazi), renamed `sys-clipboard` (`ya pkg add XYenon/clipboard` would install upstream without the changes below):

```sh
ya pkg add yongLivelo/sys-clipboard
```

`~/.config/yazi/keymap.toml`:

```toml
[[mgr.prepend_keymap]]
on = "y"
run = ["yank", "plugin sys-clipboard -- --action=copy"]
desc = "Yank selected files (copy)"

[[mgr.prepend_keymap]]
on = "x"
run = ["yank --cut", "plugin sys-clipboard -- --action=copy"]
desc = "Yank selected files (cut)"

[[mgr.prepend_keymap]]
on = "<C-p>"
run = ["plugin sys-clipboard -- --action=paste"]
desc = "Paste yanked system clipboard files"
```

## Behaviour in this copy

- Without a Wayland or X11 session (a TTY, SSH), copy and paste do nothing, silently.
- A successful paste shows a notification.
- One paste at a time: a second one while the first is still copying is refused with "A paste is still running" (per Yazi window).
- Two Yazi windows can paste into the same folder at the same moment without touching each other's files: each copy is made as `name.yazi-paste-…` beside its target and gets the real name when it is whole. If another file has taken that name by then, the question comes at that point.
- A clipboard entry that isn't a file on this machine (`smb://`, `sftp://`, `https://`, a `file://` address of another computer) can't be pasted: a message names it, and the others are pasted. If there is only such an address and an image (a browser's "copy image"), the image is pasted.
- Pasted files and folders are copied with `cp -a -H`: a yanked symlink is copied as what it points to, symlinks inside a folder stay links, permissions and times are kept (as far as the drive can store them: one without ACLs or file owners still gets the copy). A copy that fails partway removes what it made.
- A file or folder replaced by "overwrite" goes to the trash as `name.yazi-overwrite-bak` (a very long name is cut to fit; `gio trash`) instead of being deleted; if trashing fails (no trash on that drive) it is kept next to the copy with a warning; the paste still counts as done. Until the new copy is whole, the old file stays where it is under its own name.
- Quitting Yazi (it asks about unfinished tasks, then waits about 5 seconds) or closing its terminal during a paste loses no file. A copy that isn't done by then is still finished in the background if it replaces nothing; if it would replace a file, it is dropped and the old file stays. The items after it are not pasted, and `u` doesn't know about that paste.
- A power cut or `kill -9` on the copy itself can leave `name.yazi-paste-…`, an unfinished copy you can delete. In the instant when the two files swap names, it can leave the old file as `name.yazi-overwrite-bak` in the same folder: rename it back.
- Every paste is recorded for [action-history.yazi](https://github.com/yongLivelo/action-history.yazi), so `u` undoes it; after an overwrite, `u` also puts the replaced file back from the trash. It is optional: without it installed, pastes are simply not recorded. A paste with a name that has a line break or tab, or isn't valid UTF-8, is not recorded either, with a warning.
- Messages and the conflict question show a name that isn't valid UTF-8 with `?` for its non-ASCII bytes (Yazi shows nothing otherwise).

## Troubleshooting

- **`Run command failed: … not found`** on copy or paste: install `wl-clipboard` (Wayland) or `xclip` (X11).
- **Copy or paste does nothing**: ensure Yazi runs in a Wayland or X11 session.

## Tests

```sh
lua tests/main.lua
```

Plain Lua on a real temp folder, with Yazi's APIs stubbed. Prints `ok: yazi sys-clipboard`, or a `FAIL:` line per broken check and exits non-zero.

## License

AGPL-3.0, as upstream (`LICENSE`).
