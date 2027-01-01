# Poke

<img src="src/brand/mark.svg" width="112" height="112" alt="" />

Poke is a local action layer for GitHub issues. It synchronizes issues assigned
to the authenticated account, then lets you keep private notes and lightweight
tasks under each issue without adding noise to the shared GitHub history.

Poke is written in [Odin](https://odin-lang.org/docs/overview/). Its only external
library is SQLite. HTTPS uses [Odin’s TLS package](https://pkg.odin-lang.org/core/crypto/tls/)
with system certificate verification.

GitHub remains authoritative for issue metadata. Notes, task order, completion,
and focus state remain in a local SQLite database.

[Which updates belong on GitHub and which are just for me?](https://39fold.github.io/#poke)
Follow a fictional issue from the first task to a progress update.
[More projects from 39fold](https://39fold.github.io/#work)

## Features

- Account-wide assigned-issue synchronization, optionally limited to one
  organization
- Persistent private notes per issue
- Ordered, completable local tasks per issue
- A consolidated `next` view across open issues
- Offline access to previously synchronized work
- Retention of annotations when an issue closes, is unassigned, or becomes
  inaccessible
- No GitHub mutations: synchronization is read-only

## Quick start

### 1. Install Poke

The optional installers fetch the [latest published release](https://github.com/39fold/poke/releases/latest).
They verify the executable against `SHA256SUMS`, run `--help`, and install
or update Poke in your user account. To run the Odin code in this checkout
before it ships, [build from source](#development).

The Odin binaries require SQLite 3.37 or newer on Linux and macOS
(`libsqlite3-0` on Debian and Ubuntu). The Windows build includes SQLite.

Linux (x86-64 or ARM64) and macOS (Apple Silicon):

```bash
curl -fsSL https://raw.githubusercontent.com/39fold/poke/main/install.sh | bash
export PATH="$HOME/.local/bin:$PATH"
poke --help
```

Windows x86-64 (PowerShell):

```powershell
Invoke-RestMethod https://raw.githubusercontent.com/39fold/poke/main/install.ps1 | Invoke-Expression
poke --help
```

For a manual install, download the executable for your system and
`SHA256SUMS` from the [same release](https://github.com/39fold/poke/releases/latest).
Compare the file's SHA-256 hash with the entry for its exact filename using
`sha256sum` on Linux, `shasum -a 256` on macOS, or `Get-FileHash -Algorithm SHA256`
on Windows. If they match, rename the file to `poke` (`poke.exe` on Windows)
and place it in a directory on your `PATH`. On Linux and macOS, make it
executable with `chmod +x poke` before running it.

### 2. Create a GitHub token

Create a [fine-grained personal access token](https://github.com/settings/personal-access-tokens/new)
with:

- **Resource owner:** the organization whose private repositories you need
- **Expiration:** the shortest period that is practical for you
- **Repository access:** **All repositories** if listing them individually is
  impractical
- **Repository permissions:** **Issues: Read-only**; GitHub adds
  **Metadata: Read-only** automatically
- **Account and organization permissions:** none

This token can read public repositories and the selected organization's private
repositories, subject to that organization's approval and SSO policies. It
cannot modify issues, notes, or repository content. A fine-grained token has one
resource owner; use a classic PAT with the broader `repo` scope only if you must
cross several resource owners that cannot be covered by fine-grained tokens.
Poke does not need the `notifications` scope and does not use the GitHub CLI.

### 3. Keep the token out of files and shell history

On Linux desktops, store it in Secret Service (GNOME Keyring, KWallet, or a
compatible keyring):

```bash
secret-tool store \
  --label="Poke GitHub PAT" \
  application poke \
  host github.com
```

At the `Password:` prompt, paste the PAT and press Enter. Then synchronize with:

```bash
GITHUB_TOKEN="$(
  secret-tool lookup application poke host github.com
)" poke sync
```

`secret-tool` is supplied by the `libsecret-tools` package on Debian and Ubuntu.
Only synchronization needs the token; `issues`, `show`, `task`, `note`, and
`next` use the local database.

For convenient synchronization from zsh, add this to `~/.zshrc`:

```zsh
export PATH="$HOME/.local/bin:$PATH"

poke-sync() {
  local token
  if ! token="$(secret-tool lookup application poke host github.com)"; then
    print -u2 "Could not read the Poke GitHub PAT from Secret Service."
    return 1
  fi
  if [[ -z "$token" ]]; then
    print -u2 "No Poke GitHub PAT was found in Secret Service."
    return 1
  fi
  GITHUB_TOKEN="$token" command poke sync "$@"
}
```

Run `source ~/.zshrc` once, then use `poke-sync` or
`poke-sync --org example-org`. The token exists only in the environment of that
one Poke process.

On macOS or Windows, store the PAT in your system keychain or password manager
and expose it only to the synchronization process. For a non-persistent,
history-free macOS session:

```bash
printf "GitHub PAT: "
stty -echo
IFS= read -r GITHUB_TOKEN
stty echo
printf "\n"
GITHUB_TOKEN="$GITHUB_TOKEN" poke sync
unset GITHUB_TOKEN
```

For a non-persistent, history-free PowerShell session:

```powershell
$secureToken = Read-Host "GitHub PAT" -AsSecureString
$env:GITHUB_TOKEN = [Net.NetworkCredential]::new("", $secureToken).Password
poke sync
Remove-Item Env:\GITHUB_TOKEN
$secureToken = $null
```

Avoid saving the PAT in `.env`, shell-profile, or PowerShell-profile files.
Poke reads only `GITHUB_TOKEN` from the environment for authentication. If you
used a legacy plaintext token file, move the token to your keychain.

### 4. Start working

Synchronization fetches both open and closed assigned issues. `poke issues`
shows current open issues by default.

```bash
# Linux with Secret Service
GITHUB_TOKEN="$(secret-tool lookup application poke host github.com)" poke sync

# Or, when GITHUB_TOKEN is already present in this shell
poke sync
```

Use `poke ORG` to sync and list one organization's open issues. To sync without
listing them, run

```bash
poke sync --org example-org
```

After synchronizing, the following commands work offline.

## Usage

List or inspect cached issues:

```bash
poke issues
poke issues --all
poke issues --all --stale
poke show owner/repository#42
poke show https://github.com/owner/repository/issues/42
```

Add and manage local tasks:

```bash
poke task add owner/repository#42 "Reproduce the failure"
poke task add owner/repository#42 "Add a regression test"
poke task done 1
poke task reopen 1
poke task rename 1 "Reproduce on Linux"
poke task move 2 1
poke task delete 1
poke next
```

Save or read the issue's private note:

```bash
poke note set owner/repository#42 "Waiting for staging credentials"
poke note show owner/repository#42
```

Place `--db PATH` before the issue or task ID when writing a note or title.
Poke treats the remaining words as text, including words like `--help`.
Quote a multiline note as one argument to preserve indentation and trailing
newlines. Poke rejects blank notes and trims surrounding whitespace from
task titles. A task title must contain a printable character other than a
space. Poke displays issue and task titles on one line, replacing runs
of control characters and line breaks with spaces.
Run `poke help` for the complete command summary.

## Troubleshooting

- `No matching cached issues.` means no cached issues matched your filters.
  Try `poke sync` without `--org`.
- Private repositories missing from results usually mean the organization has
  not approved the token, SSO authorization is incomplete, or the token's
  repository selection is too narrow.
- If `poke` is not found after installation, start a new terminal or add
  `~/.local/bin` (Linux/macOS) or `%USERPROFILE%\.local\bin` (Windows) to
  `PATH`.
- Use `poke issues --all --stale` to inspect cached issues that closed, became
  unassigned, or became inaccessible. Local notes and tasks are retained.
- For a GitHub rate limit, Poke uses the later of the applicable retry and
  reset times, or one minute if neither is available. It retries once for
  waits of up to a minute. For longer waits it reports when to retry and exits.
- Incomplete output causes a nonzero exit. If Poke says the change was saved,
  check the result before repeating the command.
- Poke gives SQLite a two-second busy timeout. If the database stays locked,
  retry after the other writer finishes.

## Local data

The default database is:

- Linux/macOS: `$XDG_DATA_HOME/poke/poke.db` when `XDG_DATA_HOME` is absolute,
  otherwise `~/.local/share/poke/poke.db`
- Windows: `%LOCALAPPDATA%\poke\poke.db`

Override it with `POKE_DB_PATH` or `--db PATH`. Use a filesystem path.
Poke rejects SQLite `file:` URIs. On Linux and macOS, Poke creates
new database files with mode `0600` and new directories with mode `0700`.
Existing permissions are unchanged. Windows uses inherited permissions.
Poke does not encrypt the database.

Offline commands use the account from the last successful sync. Each cached
issue is keyed by that account and GitHub's global node ID. Before updating
the cache, Poke checks each issue's URL, state, assignees and, when specified,
organization. A mismatch cancels the sync.

If two syncs overlap on the same database, the first to finish keeps its
changes. The other exits without overwriting them. You can still edit notes
and tasks while Poke fetches issues.

A complete sync marks missing issues stale and preserves their notes and tasks.
A partial search leaves missing issues alone. Poke treats searches as partial
when totals change between pages, identical issues repeat, or counts disagree.
If two results share a GitHub node ID but disagree on issue data, Poke cancels
the sync and leaves the cache unchanged.

If a new issue takes over an existing reference, the old issue keeps its notes
and tasks under a local reference such as `owner/repo@41#42`. Copy the exact
reference from `poke issues --all --stale` to use with `poke show`. Poke builds
GitHub links from the repository and issue number. It hides links for archived
references because the old URL may now point to a different issue.

Poke upgrades recognized older databases automatically and rejects unrelated
databases and unsupported schema versions. If existing references differ only
in capitalization, Poke preserves each under a distinct stale reference.
Run `poke sync` to restore the current GitHub reference.

## Development

Install a recent [Odin nightly](https://odin-lang.org/docs/nightly/) with
`core:crypto/tls` and SQLite 3.37 or newer for [STRICT tables](https://sqlite.org/stricttables.html).
The rewrite was tested with Odin `dev-2026-12-nightly:709b1cf`.

- On Debian or Ubuntu, install `libsqlite3-dev` for builds and `libsqlite3-0` at runtime.
- On macOS, use the system SQLite library and Xcode command line tools.
- On Windows x64, install `sqlite3:x64-windows-static` with vcpkg and add
  its `lib` directory to the `LIB` environment variable.

```bash
mkdir -p dist
odin check src -vet -strict-style
odin test src -vet -strict-style
odin build src -o:speed -out:dist/poke
./dist/poke --help
```

Use `-out:dist/poke.exe` on Windows. Tests use local fixtures and temporary
databases. They need no GitHub credentials or network access.

The `src` directory is one Odin package. `args.odin`, `cli.odin` and
`views.odin` handle the command line. `github.odin` and `http.odin` fetch
assigned issues. `store.odin` handles the local workspace, and `sqlite.odin`
contains the SQLite bindings and schema.

## Releases

[The release workflow](.github/workflows/release.yml) tests and builds on
Linux (x86-64 and ARM64), macOS (Apple Silicon), and Windows (x86-64).
A manual run without a tag uploads build artifacts. Pushing a `v*` tag or
selecting an existing Odin release tag in a manual run publishes the
executables, release notes and `SHA256SUMS` after every build succeeds.

## Current boundary

Poke deliberately does not yet publish tasks or notes to GitHub, synchronize
between devices, provide shared boards, or implement sprints and estimation.
Those features can be added later without changing the local data boundary.

## License

MIT
