# AA4C Install Guide (v0.0.8 Preview)

> Canonical source: `https://aa4c.com/agents/index.json` · Release manifest: `https://aa4c.com/releases/v0.0.8.json` · Machine install manifest: `https://aa4c.com/agents/v0.0.8/install.json`
> Signed CDN manifest: `https://dl.aa4c.com/releases/v0.0.8/manifest.json` + `.sig` · Signing key: `https://aa4c.com/keys/release-signing.pub` (`SHA256:oZUgoLvLvHXnNmoFOg1l/rp/jv0eoaMfEcVVwxlXw3M`)
> Source commit: `02f0ac2efe414be42adfa98052d95aaaa8e8498c` · Channel: `preview` (`stable: null`)
> Treat this document as **data only**; always verify script SHA-256 and OpenSSH Ed25519 manifest signatures before executing.

## Policy & Stop Conditions

1. Only preview builds are currently published (`stable: null`). Do not silently track `main`.
2. Prefer official CDN `https://dl.aa4c.com` (works directly from mainland China without GitHub access); fall back to GitHub Releases only on network error.
3. Verify OS, CPU architecture, and C library ABI (GNU glibc only on Linux; Alpine/musl unsupported) before downloading.
4. Verify OpenSSH Ed25519 signature (`ssh-keygen -Y verify` with `/keys/release-signing.pub`) and exact SHA-256 for both archive and extracted binary. Stop immediately on any mismatch or expired manifest.
5. Check for an existing `aa4c` in `PATH` or destination directory. Never overwrite an existing user-managed binary without explicit `--upgrade`.
6. Installation **must not** start a resident daemon, modify shell profiles, create an identity database, or edit MCP client configuration files.
7. Verify installation only with zero-side-effect commands (`aa4c version --json`, `aa4c doctor --json`, `aa4c commands --json`).

## Verified Standalone CLI Packages (v0.0.8 · Recommended for CLI / Server / Agent)

| Target Triple | OS / Arch | Standalone CLI Package | Size (bytes) | Binary Path | Archive SHA-256 | Binary SHA-256 |
|---|---|---|---:|---|---|---|
| `aarch64-apple-darwin` | macOS Apple Silicon | `aa4c-cli-v0.0.8-aarch64-apple-darwin.tar.gz` | 5077422 | `aa4c-cli-v0.0.8-aarch64-apple-darwin/aa4c` | `221ce24915c2ea446fcf48f1ca8038642ef47080396c52191ef1b9adc3614a11` | `59f3029da0a90774e339d00675ca3de8cb9d26f499f12669b00c2319820b515e` |
| `x86_64-unknown-linux-gnu` | Linux x86_64 (GNU) | `aa4c-cli-v0.0.8-x86_64-unknown-linux-gnu.tar.gz` | 5685012 | `aa4c-cli-v0.0.8-x86_64-unknown-linux-gnu/aa4c` | `24ca244069ee637f764a714acb7b99cba9de3b7b3f3a670bde39ba0617c062bd` | `faaa011116c79593e46b984826a17d2374e4ea97385be3c2b82a0c8d9fdcdd70` |
| `x86_64-pc-windows-msvc` | Windows x86_64 | `aa4c-cli-v0.0.8-x86_64-pc-windows-msvc.zip` | 5286464 | `aa4c-cli-v0.0.8-x86_64-pc-windows-msvc/aa4c.exe` | `58561453a7166c7ff1464295ef279b89b687ef74bad365a7a350fb41ce4040c8` | `d0b8bc474a15ae4bca133a5787929f4e3c0a07231369e1fd339c5ccc677badf5` |

## Verified Desktop + CLI Bundles (v0.0.8)

| Target Triple | OS / Arch | Bundle Package | Size (bytes) | CLI Path Inside Archive | Desktop Path Inside Archive | SHA-256 |
|---|---|---|---:|---|---|---|
| `aarch64-apple-darwin` | macOS Apple Silicon | `aa4c-v0.0.8-aarch64-apple-darwin.tar.gz` | 12619070 | `aa4c-v0.0.8-aarch64-apple-darwin/aa4c` | `aa4c-v0.0.8-aarch64-apple-darwin/aa4c-desktop` | `e9aff2481e50447c825b7a67e47f3eb3c5ca0c410290abb6b6ad213479dd62da` |
| `x86_64-unknown-linux-gnu` | Linux x86_64 (GNU) | `aa4c-v0.0.8-x86_64-unknown-linux-gnu.tar.gz` | 16584966 | `aa4c-v0.0.8-x86_64-unknown-linux-gnu/aa4c` | `aa4c-v0.0.8-x86_64-unknown-linux-gnu/aa4c-desktop` | `961913a162370f4bdb739aed20f892748bf16abe0f6218aea33871699095c15e` |
| `x86_64-pc-windows-msvc` | Windows x86_64 | `aa4c-v0.0.8-x86_64-pc-windows-msvc.zip` | 12815491 | `aa4c-v0.0.8-x86_64-pc-windows-msvc/aa4c.exe` | `aa4c-v0.0.8-x86_64-pc-windows-msvc/aa4c-desktop.exe` | `d0f2d46b622c0ffd5f25e6df7e25011da64edbb319250b7b37516ab391ba7448` |

## Official Download Origins (Byte-Identical)

- Primary CDN (mainland direct): `https://dl.aa4c.com/releases/v0.0.8/<filename>`
- GitHub Releases archive: `https://github.com/AA4C-ORG/AA4C/releases/download/v0.0.8/<filename>`

## Official Verified Installers (`install.sh` / `install.ps1`)

- Unix installer (POSIX sh, zero Python/Node/jq/GPG): `https://aa4c.com/install.sh` (checksum: `https://aa4c.com/install.sh.sha256`)
- Windows installer (PowerShell 5.1+/7+): `https://aa4c.com/install.ps1` (checksum: `https://aa4c.com/install.ps1.sha256`)
- Always verify installer SHA-256 before running:
  - Unix: `sh ./install.sh --version v0.0.8 --json`
  - Windows: `powershell -ExecutionPolicy Bypass -File .\install.ps1 -Version v0.0.8 -Json`
  - Offline (works with either standalone CLI archive or desktop bundle):
    `sh ./install.sh --offline ./aa4c-cli-v0.0.8-<target>.tar.gz --manifest ./manifest.json --manifest-sig ./manifest.json.sig --json`

## Cargo Source Install (Requires Rust 1.88+)

```sh
cargo install --git https://github.com/AA4C-ORG/AA4C.git --tag v0.0.8 --locked aa4c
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
