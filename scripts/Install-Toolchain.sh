#!/usr/bin/env bash
# Installs the pinned toolchain for this repo into ~/.local (no sudo, no Homebrew).
# Supported: macOS on Intel (x86_64) and Apple Silicon (arm64).
# Every archive is SHA-256 verified against the publisher's checksum file before it is unpacked.
#
# Usage: scripts/Install-Toolchain.sh
# Then add ~/.local/bin to PATH (the script prints the line to add).
set -euo pipefail

# ---- Pinned versions (keep in sync with README "Prerequisites") ---------------------------
TF_VER=1.17.3
TFLINT_VER=0.66.0
PWSH_VER=7.6.10          # PowerShell LTS
FUNC_VER=4.17.0          # Azure Functions Core Tools v4
GH_VER=2.106.0
GITLEAKS_VER=8.30.1
UV_VER=0.13.12
AZ_VER=2.94.0
PRECOMMIT_VER=4.7.0
PY_VER=3.12              # uv-managed interpreter used only by azure-cli and pre-commit
PESTER_VER=6.2.0
PSSA_VER=1.25.0
# -------------------------------------------------------------------------------------------

[[ "$(uname -s)" == "Darwin" ]] || { echo "This script supports macOS only."; exit 1; }
case "$(uname -m)" in
  x86_64) TF_ARCH=amd64; PWSH_ARCH=x64;   GH_ARCH=amd64; FUNC_ARCH=x64;   GL_ARCH=x64;   UV_ARCH=x86_64 ;;
  arm64)  TF_ARCH=arm64; PWSH_ARCH=arm64; GH_ARCH=arm64; FUNC_ARCH=arm64; GL_ARCH=arm64; UV_ARCH=aarch64 ;;
  *) echo "Unsupported CPU architecture: $(uname -m)"; exit 1 ;;
esac

OPT="$HOME/.local/opt"
BIN="$HOME/.local/bin"
DL_ROOT="$(mktemp -d)"
trap 'rm -rf "$DL_ROOT"' EXIT
mkdir -p "$OPT" "$BIN"

verify() { # <file> <expected sha256>
  local actual expected
  expected=$(printf '%s' "$2" | tr 'A-F' 'a-f' | tr -d '[:space:]')
  actual=$(shasum -a 256 "$1" | cut -d' ' -f1)
  [[ -n "$expected" && "$actual" == "$expected" ]] || { echo "CHECKSUM MISMATCH: $(basename "$1")"; exit 1; }
  echo "  sha256 OK  $(basename "$1")"
}
newdir() { local d="$DL_ROOT/$1"; mkdir -p "$d"; echo "$d"; }
get()    { curl -fsSL --retry 3 -o "$2" "$1"; }
target() { local d="$OPT/$1/$2"; rm -rf "$d"; mkdir -p "$d"; echo "$d"; }
GH=https://github.com

echo "== terraform $TF_VER"
d=$(newdir terraform); f="terraform_${TF_VER}_darwin_${TF_ARCH}.zip"
get "https://releases.hashicorp.com/terraform/$TF_VER/$f" "$d/$f"
get "https://releases.hashicorp.com/terraform/$TF_VER/terraform_${TF_VER}_SHA256SUMS" "$d/sums"
verify "$d/$f" "$(grep " $f\$" "$d/sums" | cut -d' ' -f1)"
t=$(target terraform "$TF_VER"); unzip -q "$d/$f" -d "$t"; ln -sf "$t/terraform" "$BIN/terraform"

echo "== tflint $TFLINT_VER"
d=$(newdir tflint); f="tflint_darwin_${TF_ARCH}.zip"
get "$GH/terraform-linters/tflint/releases/download/v$TFLINT_VER/$f" "$d/$f"
get "$GH/terraform-linters/tflint/releases/download/v$TFLINT_VER/checksums.txt" "$d/sums"
verify "$d/$f" "$(grep " $f\$" "$d/sums" | cut -d' ' -f1)"
t=$(target tflint "$TFLINT_VER"); unzip -q "$d/$f" -d "$t"; ln -sf "$t/tflint" "$BIN/tflint"

echo "== pwsh $PWSH_VER"
d=$(newdir pwsh); f="powershell-$PWSH_VER-osx-$PWSH_ARCH.tar.gz"
get "$GH/PowerShell/PowerShell/releases/download/v$PWSH_VER/$f" "$d/$f"
get "$GH/PowerShell/PowerShell/releases/download/v$PWSH_VER/hashes.sha256" "$d/sums.utf16"
iconv -f UTF-16 -t UTF-8 "$d/sums.utf16" | tr -d '\r' > "$d/sums"   # published as UTF-16LE
verify "$d/$f" "$(grep -F "*$f" "$d/sums" | awk '{print $1}')"
t=$(target powershell "$PWSH_VER"); tar -xzf "$d/$f" -C "$t"; chmod +x "$t/pwsh"; ln -sf "$t/pwsh" "$BIN/pwsh"

echo "== func (Azure Functions Core Tools) $FUNC_VER"
d=$(newdir func); f="Azure.Functions.Cli.osx-$FUNC_ARCH.$FUNC_VER.zip"
get "$GH/Azure/azure-functions-core-tools/releases/download/$FUNC_VER/$f" "$d/$f"
get "$GH/Azure/azure-functions-core-tools/releases/download/$FUNC_VER/$f.sha2" "$d/sums"
verify "$d/$f" "$(awk '{print $1}' "$d/sums")"
t=$(target func "$FUNC_VER"); unzip -q "$d/$f" -d "$t"; chmod +x "$t/func"
[[ -f "$t/gozip" ]] && chmod +x "$t/gozip"
ln -sf "$t/func" "$BIN/func"

echo "== gh $GH_VER"
d=$(newdir gh); f="gh_${GH_VER}_macOS_${GH_ARCH}.zip"
get "$GH/cli/cli/releases/download/v$GH_VER/$f" "$d/$f"
get "$GH/cli/cli/releases/download/v$GH_VER/gh_${GH_VER}_checksums.txt" "$d/sums"
verify "$d/$f" "$(grep " $f\$" "$d/sums" | cut -d' ' -f1)"
t=$(target gh "$GH_VER"); unzip -q "$d/$f" -d "$t"; ln -sf "$t/gh_${GH_VER}_macOS_${GH_ARCH}/bin/gh" "$BIN/gh"

echo "== gitleaks $GITLEAKS_VER"
d=$(newdir gitleaks); f="gitleaks_${GITLEAKS_VER}_darwin_${GL_ARCH}.tar.gz"
get "$GH/gitleaks/gitleaks/releases/download/v$GITLEAKS_VER/$f" "$d/$f"
get "$GH/gitleaks/gitleaks/releases/download/v$GITLEAKS_VER/gitleaks_${GITLEAKS_VER}_checksums.txt" "$d/sums"
verify "$d/$f" "$(grep " $f\$" "$d/sums" | cut -d' ' -f1)"
t=$(target gitleaks "$GITLEAKS_VER"); tar -xzf "$d/$f" -C "$t"; ln -sf "$t/gitleaks" "$BIN/gitleaks"

echo "== uv $UV_VER"
d=$(newdir uv); f="uv-$UV_ARCH-apple-darwin.tar.gz"
get "$GH/astral-sh/uv/releases/download/$UV_VER/$f" "$d/$f"
get "$GH/astral-sh/uv/releases/download/$UV_VER/$f.sha256" "$d/sums"
verify "$d/$f" "$(awk '{print $1}' "$d/sums")"
t=$(target uv "$UV_VER"); tar -xzf "$d/$f" -C "$t"
ln -sf "$t/uv-$UV_ARCH-apple-darwin/uv" "$BIN/uv"; ln -sf "$t/uv-$UV_ARCH-apple-darwin/uvx" "$BIN/uvx"

export PATH="$BIN:$PATH"

echo "== Python $PY_VER (uv-managed)"
uv python install "$PY_VER" --quiet

# --no-build: newer cryptography/bcrypt releases ship no Intel-mac wheels; this makes uv pick the
# newest versions that do, instead of compiling from source (which needs Rust + OpenSSL).
echo "== azure-cli $AZ_VER"
uv tool install --quiet --force --python "$PY_VER" --no-build "azure-cli==$AZ_VER"

echo "== pre-commit $PRECOMMIT_VER"
uv tool install --quiet --force --python "$PY_VER" --no-build "pre-commit==$PRECOMMIT_VER"

echo "== PowerShell modules: Pester $PESTER_VER, PSScriptAnalyzer $PSSA_VER"
pwsh -NoProfile -NonInteractive -Command "
  \$ErrorActionPreference = 'Stop'
  Install-Module Pester           -RequiredVersion $PESTER_VER -Scope CurrentUser -Force -SkipPublisherCheck -Repository PSGallery
  Install-Module PSScriptAnalyzer -RequiredVersion $PSSA_VER   -Scope CurrentUser -Force -Repository PSGallery
"

echo
echo "Done. If ~/.local/bin is not on your PATH yet, add this line to ~/.zprofile and open a new terminal:"
echo '  export PATH="$HOME/.local/bin:$PATH"'
