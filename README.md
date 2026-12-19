# gretong

Local OpenAI-compatible gateway for free-tier models. One binary, one command: run it, point any OpenAI client at `http://127.0.0.1:20218/v1`, and pick a `@grt/*` model.

![gretong panel](screenshot.jpg)

## Install

Download the archive for your platform from [Releases](https://github.com/TkgJamuKeliling/gretong/releases), verify against `SHA256SUMS`, and run `./gretong`.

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

## License

MIT — see [LICENSE](LICENSE).
