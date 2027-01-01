#!/bin/bash
set -euo pipefail

: "${HOME:?HOME must be set}"

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  *) echo "Error: Poke supports Linux and macOS." >&2; exit 1 ;;
esac

case "$(uname -m)" in
  x86_64) architecture=x86_64 ;;
  arm64 | aarch64) architecture=aarch64 ;;
  *) echo "Error: Poke supports x86-64 and ARM64." >&2; exit 1 ;;
esac

# Rosetta reports x86_64 on Apple Silicon.
if [[ "$os" == darwin && "$architecture" == x86_64 ]]; then
  if [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || true)" != 1 ]]; then
    echo "Error: Prebuilt Poke binaries for macOS require Apple Silicon." >&2
    exit 1
  fi
  architecture=aarch64
fi

if command -v sha256sum >/dev/null 2>&1; then
  checksum=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  checksum=(shasum -a 256)
else
  echo "Error: sha256sum or shasum is required to verify the download." >&2
  exit 1
fi

binary_name="poke-${os}-${architecture}"
install_dir="${HOME}/.local/bin"
installed_path="${install_dir}/poke"
release_base_url="https://github.com/39fold/poke/releases/latest/download"

# Stage on the destination filesystem so replacement is a single rename.
mkdir -p "$install_dir"
temporary_dir=$(mktemp -d "${install_dir}/.poke-install.XXXXXXXX")
trap 'rm -rf "$temporary_dir"' EXIT
binary_path="${temporary_dir}/${binary_name}"
checksums_path="${temporary_dir}/SHA256SUMS"
curl_options=(--disable --fail --silent --show-error --location --proto '=https' --tlsv1.2)

echo "Installing Poke for ${os}-${architecture}..."
curl "${curl_options[@]}" --output "$checksums_path" "${release_base_url}/SHA256SUMS"
expected_hash=$(
  awk -v asset="$binary_name" '
    { sub(/\r$/, "") }
    $2 == asset || $2 == "*" asset { count++; hash = tolower($1); fields = NF }
    END { if (count == 1 && fields == 2) print hash }
  ' "$checksums_path"
)
if [[ ! "$expected_hash" =~ ^[0-9a-f]{64}$ ]]; then
  echo "Error: Expected one valid SHA256SUMS entry for ${binary_name}." >&2
  exit 1
fi

curl "${curl_options[@]}" --output "$binary_path" "${release_base_url}/${binary_name}"
actual_hash=$("${checksum[@]}" < "$binary_path")
if [[ "${actual_hash%% *}" != "$expected_hash" ]]; then
  echo "Error: Checksum verification failed for ${binary_name}." >&2
  exit 1
fi

chmod 0755 "$binary_path"
if ! "$binary_path" --help >/dev/null; then
  echo "Error: The downloaded executable failed its smoke test." >&2
  exit 1
fi
if [[ -d "$installed_path" ]]; then
  echo "Error: ${installed_path} is a directory." >&2
  exit 1
fi
mv -f "$binary_path" "$installed_path"

echo "Poke installed to ${installed_path}"
if [[ ":${PATH}:" != *":${install_dir}:"* ]]; then
  echo "Add this line to your shell profile, then start a new terminal:"
  echo 'export PATH="$HOME/.local/bin:$PATH"'
fi
echo "Run 'poke --help' to get started."
