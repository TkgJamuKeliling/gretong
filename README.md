# gretong

Local OpenAI- and Anthropic-compatible gateway for free-tier models. One binary, one command: run it, point any OpenAI or Anthropic client at `http://127.0.0.1:20218/v1`, and pick a `@grt/*` model.

![gretong panel](screenshot.jpg)

## Install

### Automatic (recommended)

macOS and Linux:

```bash
curl -fsSL https://github.com/TkgJamuKeliling/gretong/releases/latest/download/install.sh | sh
```

If `curl` is not installed, use `wget`:

```bash
wget -qO- https://github.com/TkgJamuKeliling/gretong/releases/latest/download/install.sh | sh
```

Windows (PowerShell), one line — paste all of it at once:

```powershell
$p="$env:TEMP\gretong-install.cmd"; Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/TkgJamuKeliling/gretong/releases/latest/download/install.cmd" -OutFile $p; Unblock-File $p; & $p
```

The installer picks the archive for this machine, verifies it against `SHA256SUMS`, installs `gretong` to `~/.local/bin` (Windows: `%LOCALAPPDATA%\Programs\gretong`), adds that folder to your `PATH`, keeps the store private (`~/.gretong/store`), and prints the installed version. It also sets up exit routes: four local tunnels (`~/.gretong/warp/`, client pinned to wireproxy v1.1.3) are registered and started, and `~/.gretong/proxies.txt` is written for you. Nothing else to configure — run `gretong` and it works. Run the same command again later to upgrade.

Want to look first? Add `--check` to see what it would do, or `--dry-run` to see the plan. On Windows use `-Check` or `-DryRun` (or pass `--check` / `--dry-run` to `install.cmd`). Pin a release with `--tag v1.0.5` (`-Tag v1.0.5`).

Set `GRETONG_NO_PROXIES=1` before running the installer to skip route provisioning.

### Manual

Download the archive for your platform from [Releases](https://github.com/TkgJamuKeliling/gretong/releases), verify against `SHA256SUMS`, extract, and run `./gretong`.

Supported targets: macOS (arm64, x86_64), Linux (x86_64, aarch64), Windows (x86_64).

## Usage

```
gretong            start the service when needed, then open the panel
gretong start      start the service and farming, no panel
gretong status     one-line service summary
gretong stop       stop the service and farming
gretong models     list the @grt/* models
gretong combo      list, add, set, or remove model groups
gretong doctor     check port, pool, and lane health
gretong --version  print the version
gretong update     download and install a newer release
gretong autostart  install, remove, or status the login service
```

## API

OpenAI-compatible: `POST /v1/chat/completions`, `POST /v1/responses` (Responses API, used by Codex), and `GET /v1/model_catalog` (Codex model catalog). Anthropic-compatible: `POST /v1/messages`. All live under `http://127.0.0.1:20218/v1`, and any non-empty string works as the API key. List the `@grt/*` models with `curl http://127.0.0.1:20218/v1/models`; every entry carries `context_length`, `max_output_tokens`, and `capabilities` when the provider reports them.

OpenAI SDK (Python):

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:20218/v1", api_key="any-string-works")
print(client.chat.completions.create(
    model="@grt/deepseek-v4.1-flash",
    messages=[{"role": "user", "content": "Hello!"}],
).choices[0].message.content)
```

Anthropic SDK (Python):

```python
from anthropic import Anthropic

client = Anthropic(base_url="http://127.0.0.1:20218/v1", api_key="any-string-works")
print(client.messages.create(
    model="@grt/gemma-4-26b-a4b-it",
    max_tokens=1024,
    messages=[{"role": "user", "content": "Hello!"}],
).content[0].text)
```

## Farming

The service registers accounts for you and keeps them rotating. The provider counts sign-ups per network, so one address stops producing after a few accounts and the farm waits instead of hammering it.

The installer already provisions four exit routes and writes them to `~/.gretong/proxies.txt`, one proxy URL per line:

```
socks5h://127.0.0.1:56661
socks5h://127.0.0.1:55850
socks5h://127.0.0.1:57608
socks5h://127.0.0.1:45874
```

`gretong start` restarts the tunnels if they are down, so routes come back after a reboot. To use your own routes, replace the file (the installer leaves any `proxies.txt` without its marker header untouched):

```
http://127.0.0.1:1080
socks5h://127.0.0.1:1081
```

Blank lines and `#` comments are ignored, and the file is re-read when it changes, so routes can be added while the service runs. Without the file the service uses `GRETONG_PROXIES` (comma-separated), then a direct connection. `gretong doctor` prints `routes: N` for the route count.

## Credits

- [caveman](https://github.com/juliusbrussee/caveman) — terse reply style
- [ponytail](https://github.com/dietrichgebert/ponytail) — deliberate simplification markers
- [rtk](https://github.com/rtk-ai/rtk) — token-optimized command output
- [petani-proxy](https://github.com/itzluthfi/petani-proxy) — inspiration

## License

MIT — see [LICENSE](LICENSE).
