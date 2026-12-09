# Language servers in Pcode.app

Pcode.app's [Files editor](app/files.md) runs your installed language servers (LSP) on demand per language and project root for `⌘`-click jump to definition and symbol completions. Nothing is bundled in the app: it uses the servers already on your machine.

## Per-project `mise`, `asdf`, and `direnv` environment capture

Because macOS GUI apps inherit `launchd`'s minimal `PATH`, language servers installed through version managers or virtual environments normally fail to resolve outside a terminal. Pcode.app captures your login shell's environment inside each project root so `mise`, `asdf`, and project virtual environments resolve the same way they do in your shell. When `direnv` is on `PATH` and the project has an allowed `.envrc`, its exported variables are merged in too.

Project roots are chosen from the nearest ancestor containing a language marker (`pyproject.toml`, `tsconfig.json`, `go.mod`, `Cargo.toml`, `Package.swift`, `compile_commands.json`, or `.git`), falling back to the session directory.

## Supported languages

When a language lists more than one command, the first executable found wins.

| Language | Extensions | Default commands | Install |
| --- | --- | --- | --- |
| Python | `.py`, `.pyi` | `basedpyright-langserver --stdio`, then `pyright-langserver --stdio` | `npm i -g basedpyright` or `pipx install basedpyright` (`pyright` also works) |
| TypeScript / JavaScript | `.ts`, `.mts`, `.cts`, `.tsx`, `.js`, `.mjs`, `.cjs`, `.jsx` | `typescript-language-server --stdio` | `npm i -g typescript typescript-language-server` |
| Go | `.go` | `gopls` | `go install golang.org/x/tools/gopls@latest` |
| Rust | `.rs` | `rust-analyzer` | `rustup component add rust-analyzer` |
| Swift | `.swift` | `sourcekit-lsp` (`PATH` or `xcrun --find`) | Ships with Xcode, or `xcode-select --install` |
| C / C++ / Objective-C | `.c`, `.h`, `.cc`, `.cpp`, `.cxx`, `.hpp`, `.hh`, `.hxx`, `.m`, `.mm` | `clangd` | `xcode-select --install`, or `brew install llvm` and put its `bin` on `PATH` |

## Missing servers, folder trust, and overrides

If a language server is missing or keeps crashing, a dismissible hint strip appears above the editor with the install command and **Re-check** (or **Retry**). After installing a server, click **Re-check** or switch back to Pcode.app to start it without restarting the app. In untrusted folders, language servers stay paused until you click **Trust Folder**.

Open **Settings > Language Servers** (`⌘,`) to override or disable any language:

![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](assets/screenshots/app/settings-language-servers-light.png#only-light){ .shot-medium }
![Pcode Settings Language Servers tab showing Python, TypeScript/JS, Go, Rust, Swift, and C/C++ configuration](assets/screenshots/app/settings-language-servers-dark.png#only-dark){ .shot-medium }

*Settings > Language Servers auto-detects installed servers and lets you override or disable any language.*

- Enter a custom command line (such as `pylsp --verbose` or `~/.local/bin/gopls`) to override the built-in command; clear the field to return to auto-detection.
- The status line under each field shows which executable resolved from your home folder's login shell (projects with their own `mise` or `direnv` setup can still resolve differently inside that directory). Click **Check Again** after installing a server.
- Click **Reset** to restore a language's default command, re-enable it, and un-dismiss its editor hint.

Changes apply immediately to open Files editors.
