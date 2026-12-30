# Set up guiport with an AI agent

You are an AI agent helping the human set up guiport on this computer. Keep the
human informed before changing system state. Never dismiss, approve, or bypass
an operating-system permission dialog on the human's behalf.

## 1. Choose a setup path

| Path | What to do |
| --- | --- |
| Install the CLI | If `guiport` is not installed, use the instructions for this operating system below. |
| Grant permissions and verify | Run `guiport doctor`. On macOS, if a required permission is missing, explain what the human needs to approve and use `guiport doctor --fix` to open the relevant settings. |
| Connect over MCP | Make sure the CLI is installed, add the standard `mcpServers` configuration below to an MCP-compatible client, then reload that client. |

If the human only needs one path, follow that path. MCP setup needs the CLI
installed first.

## 2. Install guiport

### macOS 13 or later

Homebrew is the recommended install:

```sh
brew install edihasaj/guiport/guiport
```

The signed universal macOS release is also available from the
[guiport releases](https://github.com/edihasaj/guiport/releases/latest). For
the install script and source-build instructions, see the
[install guide](https://github.com/edihasaj/guiport/blob/main/INSTALL.md).

### Windows 10 or later, x64

Download and unzip the latest `guiport-<version>-windows-x64.zip` from the
[guiport releases](https://github.com/edihasaj/guiport/releases/latest). Keep
the bundled Swift runtime DLLs next to `guiport.exe` and add the extracted
folder to the user's PATH. From that folder, the install guide verifies the
binary with:

```powershell
.\guiport.exe --version
```

### Linux, x86_64

For the prebuilt binary (glibc 2.35 or later):

```sh
curl -fsSL https://github.com/edihasaj/guiport/releases/latest/download/guiport-linux-x86_64.tar.gz | tar xz
sudo install guiport /usr/local/bin/guiport
```

guiport uses desktop runtime tools for input and screenshots. Install the
packages for the current session (X11 or Wayland) as listed in the
[Linux install guide](https://github.com/edihasaj/guiport/blob/main/INSTALL.md#runtime-tooling).

## 3. Verify and handle OS permissions

Run:

```sh
guiport doctor
```

On macOS, guiport needs **Accessibility** and **Screen Recording** permission.
If either is missing, tell the human which permission is needed, then run
`guiport doctor --fix` to open the relevant macOS settings. The human must
approve the OS prompts and enable guiport in **System Settings → Privacy &
Security**. Do not interact with those prompts for them or try to work around
the permission controls. Run `guiport doctor` again after the human grants
access.

## 4. Connect an MCP-compatible client

For a client that supports local stdio MCP servers and uses the `mcpServers`
configuration shape, add:

```json
{
  "mcpServers": {
    "guiport": {
      "command": "guiport",
      "args": ["serve", "--mcp"]
    }
  }
}
```

The server uses standard input and output. On Windows with the standalone
release, use `guiport.exe` as the command and keep its folder on PATH. If the
client requires an absolute executable path, use the installed guiport path.
After saving the configuration, reload the client and confirm its guiport tools
are available.

## 5. Smoke test and read next

Run this CLI smoke test and inspect the returned JSON:

```sh
guiport apps --json
```

Read the [guiport overview for AI agents](https://guiport.dev/llms.txt) and the
[guiport source repository](https://github.com/edihasaj/guiport) for more
information.
