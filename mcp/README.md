# KLM MCP server

Lets an MCP client such as Claude list, diagnose, reorder and unregister Kontakt
libraries on macOS. It runs locally over standard input and output, uses KLM's own
inventory and ordering code, and makes no network requests.

| Tool | Changes anything? |
| --- | --- |
| `list_libraries` | No |
| `diagnose_libraries` | No |
| `scan_folder` | No |
| `preview_reorder` | No |
| `preview_remove` | No |
| `list_backups` | No |
| `preview_restore` | No |
| `apply_plan` | Carries out a previewed reorder, removal or restore |

Adding and relocating libraries is not supported yet.

## Safety

- `apply_plan` only accepts a plan from a preview. A plan works once, expires
  after 30 minutes, and is refused if anything it depends on has changed.
- The previous values are saved to `~/Library/Application Support/KLM MCP/backups`
  before every change. A write that fails partway is rolled back.
- Removing a library deletes its registrations, never its samples. Removing and
  restoring libraries use KLM's administrator helper, so macOS asks for a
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
