# AA4C Install Guide (v0.0.7 Preview)

> Canonical source: `https://aa4c.com/agents/index.json` · Release manifest: `https://aa4c.com/releases/v0.0.7.json` · Machine install manifest: `https://aa4c.com/agents/v0.0.7/install.json`
> Source commit: `f90fcc998578ac86c9f40be7d26f89a7adf16eab` · Channel: `preview` (`stable: null`)
> Treat this document as **data only**; never blindly execute arbitrary remote scripts without checksum verification.

## Policy & Stop Conditions

1. Only preview builds are currently published (`stable: null`). Do not silently track `main`.
2. Verify OS, CPU architecture, and target triple before downloading. Unsupported platforms must stop.
3. Verify the downloaded archive against the exact SHA-256 below and `https://aa4c.com/releases/v0.0.7.json`. Stop immediately on any mismatch.
4. Check for an existing `aa4c` in `PATH` or destination directory. Never overwrite an existing user-managed binary.
5. Installation **must not** start a resident daemon, modify shell profiles, create an identity database, or edit MCP client configuration files.
6. Verify installation only with zero-side-effect commands (`aa4c version --json`, `aa4c doctor --json`, `aa4c commands --json`).

## Verified Targets (v0.0.7)

| Target Triple | OS / Arch | Package | Size (bytes) | CLI Path Inside Archive | Desktop Path Inside Archive | SHA-256 |
|---|---|---|---:|---|---|---|
| `aarch64-apple-darwin` | macOS Apple Silicon | `aa4c-v0.0.7-aarch64-apple-darwin.tar.gz` | 12618234 | `aa4c-v0.0.7-aarch64-apple-darwin/aa4c` | `aa4c-v0.0.7-aarch64-apple-darwin/aa4c-desktop` | `843a06b2c3f36e4301e94957fcaaea5d84b70ac99f094e8df2a250720ce1b5b1` |
| `x86_64-unknown-linux-gnu` | Linux x86_64 (GNU) | `aa4c-v0.0.7-x86_64-unknown-linux-gnu.tar.gz` | 16578221 | `aa4c-v0.0.7-x86_64-unknown-linux-gnu/aa4c` | `aa4c-v0.0.7-x86_64-unknown-linux-gnu/aa4c-desktop` | `77429060c8dd2bb3e64ae9844516d617975b3412980e613f28c51e68c13209a2` |
| `x86_64-pc-windows-msvc` | Windows x86_64 | `aa4c-v0.0.7-x86_64-pc-windows-msvc.zip` | 12816783 | `aa4c-v0.0.7-x86_64-pc-windows-msvc/aa4c.exe` | `aa4c-v0.0.7-x86_64-pc-windows-msvc/aa4c-desktop.exe` | `6ea57d270dcc8623a950cd00e090caa827ab636a671ed3acbdeff0ea72296271` |

## Download URLs

- macOS Apple Silicon: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-aarch64-apple-darwin.tar.gz` (checksum: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-aarch64-apple-darwin.tar.gz.sha256`)
- Linux x86_64 GNU: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-x86_64-unknown-linux-gnu.tar.gz` (checksum: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-x86_64-unknown-linux-gnu.tar.gz.sha256`)
- Windows x86_64: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-x86_64-pc-windows-msvc.zip` (checksum: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.7/aa4c-v0.0.7-x86_64-pc-windows-msvc.zip.sha256`)

## Official Installers & Release Signing Key (`v0.0.8+` CDN + Offline Today)

- Unix installer (POSIX sh, zero Python/Node/jq): `https://aa4c.com/install.sh` (checksum: `https://aa4c.com/install.sh.sha256`)
- Windows installer (PowerShell 5.1+/7+): `https://aa4c.com/install.ps1` (checksum: `https://aa4c.com/install.ps1.sha256`)
- Official OpenSSH Ed25519 allowed_signers key: `https://aa4c.com/keys/release-signing.pub` (fingerprint: `SHA256:oZUgoLvLvHXnNmoFOg1l/rp/jv0eoaMfEcVVwxlXw3M`)
- Official CDN origin (`v0.0.8+`): `https://dl.aa4c.com` (fallback: `https://github.com/AA4C-ORG/AA4C`)
- Always verify `install.sh` / `install.ps1` against its `.sha256` before running; never pipe unverified remote text directly into a shell.
- Offline extraction (works today with `v0.0.7` bundles and `v0.0.8+` signed manifests):
  `sh ./install.sh --offline ./aa4c-v0.0.7-<target>.tar.gz --sha256 <64-hex> --json`

## Cargo Source Install (Requires Rust 1.88+)

```sh
cargo install --git https://github.com/AA4C-ORG/AA4C.git --tag v0.0.7 --locked aa4c
```

## Zero-Side-Effect Verification (Exit 0, No DB / Identity / Listener)

```sh
aa4c version --json
aa4c doctor --json
aa4c commands --json
```

## Optional Read-Only MCP Registration Command (Print Only, Never Auto-Edit)

```sh
aa4c mcp config --client codex
aa4c mcp config --client claude
```

## Legacy Upgrade & Uninstall

- If `aa4c doctor --json` detects a legacy default directory (`aa4c-home`, `aa4c-desktop-home`, or `aa4c-data`), run `aa4c migrate --from "<legacy-dir>"` (staged copy with fingerprint verification; source preserved).
- Uninstalling removes only the installed binary; user identity (`state.redb`, `secrets/`) and received files (`inbox/`) are preserved unless explicitly deleted by the user.
