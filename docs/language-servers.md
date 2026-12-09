# Language servers in Pcode.app

Pcode.app's [Files editor](app/files.md) runs language servers (LSP) in the background for open
source files. Nothing is bundled in the app: it uses the servers you already
have installed and starts one on demand per language and project root.

## What works

Command-click a symbol to jump to its definition, whether in the same file,
elsewhere in the repository, or inside an external package or SDK. When there
is more than one match, pick the target from the list.

As you type, and after server trigger characters such as `.`, the editor
requests symbol completions from the running language server.

While a server is running for the active file, its name and a green dot appear
at the right end of the open-file tab strip.

## Supported languages

Pcode.app ships with built-in definitions for six language families. When a
language lists more than one command, the first executable found wins.

| Language | Extensions | Default commands | Install |
| --- | --- | --- | --- |
| Python | `.py`, `.pyi` | `basedpyright-langserver --stdio`, then `pyright-langserver --stdio` | `npm i -g basedpyright` or `pipx install basedpyright` (`pyright` also works) |
| TypeScript / JavaScript | `.ts`, `.mts`, `.cts`, `.tsx`, `.js`, `.mjs`, `.cjs`, `.jsx` | `typescript-language-server --stdio` | `npm i -g typescript typescript-language-server` |
| Go | `.go` | `gopls` | `go install golang.org/x/tools/gopls@latest` |
| Rust | `.rs` | `rust-analyzer` | `rustup component add rust-analyzer` |
| Swift | `.swift` | `sourcekit-lsp` (`PATH` or `xcrun --find`) | Ships with Xcode, or `xcode-select --install` |
| C / C++ / Objective-C | `.c`, `.h`, `.cc`, `.cpp`, `.cxx`, `.hpp`, `.hh`, `.hxx`, `.m`, `.mm` | `clangd` | `xcode-select --install`, or `brew install llvm` and put its `bin` on `PATH` |

## Environments and missing servers

Because macOS GUI apps inherit launchd's minimal `PATH`, Pcode.app captures
your login shell's environment in each project root so per-directory tool
versions (`mise`, `asdf`, virtual environments) resolve as they do in a
terminal. When `direnv` is on `PATH` and the project has an allowed `.envrc`,
its exported variables are merged in too.

Project roots are chosen from the nearest ancestor containing a language marker
(such as `pyproject.toml`, `tsconfig.json`, `go.mod`, `Cargo.toml`,
`Package.swift`, `compile_commands.json`, or `.git`), falling back to the
session directory.

If a file's language server is missing or keeps crashing, a quiet strip appears
above the editor with the install command, a **Re-check** (or **Retry**)
button, a link to Settings, and a close button to hide the hint for that
language. After installing a server, click **Re-check** or switch back to
Pcode.app to start it without restarting the app.

In untrusted folders, language servers stay paused until you click **Trust
Folder** on the `Code intelligence paused in untrusted folder` banner.

## Configuring in Settings

Open **Pcode Settings** (`⌘,`) and go to the **Language Servers** tab:

![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](assets/screenshots/app/settings-language-servers-light.png#only-light){ .shot-medium }
![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](assets/screenshots/app/settings-language-servers-dark.png#only-dark){ .shot-medium }

*Settings > Language Servers auto-detects installed servers and lets you override or disable any language.*

- Turn any language on or off with its checkbox.
- Enter a custom command line (executable or path plus flags, such as
  `pylsp --verbose` or `~/.local/bin/gopls`) to override the built-in command.
  Clear the field to go back to auto-detection.
- Check the status line under each field to see which executable resolved from
  your home folder's login shell, or click **Check Again** after installing a
  server (projects with their own `mise` or `direnv` setup may still resolve
  differently inside that directory).
- Click **Reset** on a language to restore its default command, re-enable it,
  and show its editor hint again if you dismissed it.

Changes take effect immediately for open Files editors.
