# gretong

Local OpenAI-compatible gateway for free-tier models. One binary, one command: run it, point any OpenAI client at `http://127.0.0.1:20218/v1`, and pick a `@grt/*` model.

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

The installer picks the archive for this machine, verifies it against `SHA256SUMS`, installs `gretong` to `~/.local/bin` (Windows: `%LOCALAPPDATA%\Programs\gretong`), adds that folder to your `PATH`, keeps the store private (`~/.gretong/store`), and prints the installed version. Run the same command again later to upgrade.

Want to look first? Add `--check` to see what it would do, or `--dry-run` to see the plan. On Windows use `-Check` or `-DryRun` (or pass `--check` / `--dry-run` to `install.cmd`). Pin a release with `--tag v1.0.0` (`-Tag v1.0.0`).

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
gretong --update   check for a newer release
```

## Farming

The service registers accounts for you and keeps them rotating. The provider counts sign-ups per network, so one address stops producing after a few accounts and the farm waits instead of hammering it. Give it more exit routes by writing them to `~/.gretong/proxies.txt`, one proxy URL per line:

```
http://127.0.0.1:1080
socks5h://127.0.0.1:1081
```

Blank lines and `#` comments are ignored, and the file is re-read when it changes, so routes can be added while the service runs. Without the file the service uses `GRETONG_PROXIES` (comma-separated), then a direct connection.

A fresh install has no proxy file, so it farms over the direct connection only. That route burns on the first sign-up cap: `gretong doctor` then prints `pool: absent` and the log shows `no fresh exit route left`. Add routes to keep farming.

## Credits

- [caveman](https://github.com/juliusbrussee/caveman) — terse reply style
- [ponytail](https://github.com/dietrichgebert/ponytail) — deliberate simplification markers
- [rtk](https://github.com/rtk-ai/rtk) — token-optimized command output
- [petani-proxy](https://github.com/itzluthfi/petani-proxy) — inspiration

## License

MIT — see [LICENSE](LICENSE).
