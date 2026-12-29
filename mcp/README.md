# KLM MCP server

Lets an MCP client such as Claude list, diagnose, install, relocate, reorder and
unregister Kontakt libraries on macOS. It runs locally over standard input and output, uses KLM's own
inventory and ordering code, and makes no network requests.

| Tool | Changes anything? |
| --- | --- |
| `list_libraries` | No |
| `diagnose_libraries` | No |
| `scan_folder` | No |
| `preview_install` | No |
| `preview_relocate` | No |
| `preview_reorder` | No |
| `preview_remove` | No |
| `list_backups` | No |
| `preview_restore` | No |
| `apply_plan` | Carries out a previewed install, relocation, reorder, removal or restore |

Installing means registering a library folder that is already on disk, as the app's
Add button does. Nothing is downloaded, unpacked, copied or activated.

Relocating points a registered library at the folder it is in now, after that folder was
moved or renamed. The folder must contain the same library.

## Safety

- `apply_plan` only accepts a plan from a preview. A plan works once, expires
  after 30 minutes, and is refused if anything it depends on has changed.
- The previous values are saved to `~/Library/Application Support/KLM MCP/backups`
  before every change that replaces or deletes any. A write that fails partway is
  rolled back.
- Installing skips libraries that are already registered. Undo it by removing the
  library again.
- Removing a library deletes its registrations, never its samples. Installing,
  relocating, removing and restoring libraries use KLM's administrator helper, so macOS asks for a
  password each time.
- Changes are refused while the Kontakt application is open. Kontakt running as
  a plug-in cannot be detected, so close your DAW as well.
- As in the app, saving an order turns off Kontakt's A-Z sorting. Restoring a
  backup puts that setting back too.

## Build and register

Requires Flutter and Xcode.

```bash
flutter pub get
mcp/build.sh
claude mcp add --scope user klm -- "$HOME/Library/Application Support/KLM MCP/bin/klm-mcp"
```

Run `mcp/build.sh` again after changing the server.
