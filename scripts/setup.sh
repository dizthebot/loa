#!/bin/bash
set -e

TMP_DIRS=()

cleanup() {
    for d in "${TMP_DIRS[@]}"; do
        if [ -n "$d" ] && [ -d "$d" ]; then
            rm -rf "$d"
        fi
    done
}
trap cleanup EXIT

prompt_read() {
    local prompt_text="$1"
    local var_name="$2"
    if [ -z "${LOA_SETUP_USE_STDIN:-}" ] && (exec < /dev/tty) 2>/dev/null; then
        read -r -p "$prompt_text" "$var_name" < /dev/tty
    else
        read -r -p "$prompt_text" "$var_name" || true
    fi
}

download_file() {
    local url="$1"
    local dest="$2"
    local show_progress="${3:-0}"
    if [ "$show_progress" -eq 1 ] && command -v wget >/dev/null 2>&1; then
        wget -q --show-progress -O "$dest" "$url"
    elif command -v curl >/dev/null 2>&1; then
        if [ "$show_progress" -eq 1 ]; then
            curl -fL --progress-bar -o "$dest" "$url"
        else
            curl -fsSL -o "$dest" "$url"
        fi
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$url"
    else
        echo "Error: Neither curl nor wget is installed."
        return 1
    fi
}

detect_elf_arch() {
    local bin_path="$1"
    if [ ! -f "$bin_path" ]; then
        echo ""
        return
    fi
    if command -v od >/dev/null 2>&1; then
        local magic
        magic=$(od -An -tx1 -N 4 "$bin_path" 2>/dev/null | tr -d ' \n')
        if [ "$magic" != "7f454c46" ]; then
            echo "non-elf"
            return
        fi
        local machine
        machine=$(od -An -tu2 -j 18 -N 2 "$bin_path" 2>/dev/null | tr -d ' \n')
        case "$machine" in
            62)  echo "amd64" ;;
            183) echo "arm64" ;;
            *)   echo "unknown($machine)" ;;
        esac
    elif command -v file >/dev/null 2>&1; then
        local desc
        desc=$(file "$bin_path" 2>/dev/null || true)
        if ! echo "$desc" | grep -q "ELF"; then
            echo "non-elf"
        elif echo "$desc" | grep -q "x86-64"; then
            echo "amd64"
        elif echo "$desc" | grep -qi "aarch64"; then
            echo "arm64"
        else
            echo "unknown"
        fi
    else
        echo ""
    fi
}

main() {
    LOCAL_MODE=0
    if [ "${1:-}" == "--local" ]; then
        LOCAL_MODE=1
    fi

    # Only resolve SCRIPT_DIR when executed as a file (never when piped via curl | bash)
    SCRIPT_DIR=""
    if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
        SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi

    echo "Setting up Loa..."

    ARCH=$(uname -m)
    if [ "$ARCH" == "x86_64" ]; then
        LOA_ARCH="amd64"
        ASTGREP_ARCH="x86_64-unknown-linux-gnu.zip"
    elif [ "$ARCH" == "aarch64" ] || [ "$ARCH" == "arm64" ]; then
        LOA_ARCH="arm64"
        ASTGREP_ARCH="aarch64-unknown-linux-gnu.zip"
    else
        echo "Unsupported architecture: $ARCH"
        exit 1
    fi

    BIN_DIR="$HOME/.loa/bin"
    mkdir -p "$BIN_DIR"

    if [ ! -f "$BIN_DIR/ast-grep" ]; then
        if ! command -v unzip >/dev/null 2>&1; then
            echo "Warning: unzip not found; skipping ast-grep download. Install ast-grep manually or install unzip and re-run setup."
        else
            echo "Downloading ast-grep (sg) for $ARCH..."
            URL=""
            if command -v curl >/dev/null 2>&1; then
                URL=$(curl -fsSL https://api.github.com/repos/ast-grep/ast-grep/releases/latest 2>/dev/null | grep browser_download_url | grep "$ASTGREP_ARCH" | head -n 1 | cut -d '"' -f 4 || true)
            elif command -v wget >/dev/null 2>&1; then
                URL=$(wget -qO- https://api.github.com/repos/ast-grep/ast-grep/releases/latest 2>/dev/null | grep browser_download_url | grep "$ASTGREP_ARCH" | head -n 1 | cut -d '"' -f 4 || true)
            fi
            if [ -n "$URL" ]; then
                ASTGREP_TMP=$(mktemp -d)
                TMP_DIRS+=("$ASTGREP_TMP")
                if download_file "$URL" "$ASTGREP_TMP/ast-grep.zip"; then
                    unzip -qo "$ASTGREP_TMP/ast-grep.zip" -d "$BIN_DIR"
                    if [ -f "$BIN_DIR/ast-grep" ]; then
                        chmod +x "$BIN_DIR/ast-grep"
                    elif [ -f "$BIN_DIR/sg" ]; then
                        mv "$BIN_DIR/sg" "$BIN_DIR/ast-grep"
                        chmod +x "$BIN_DIR/ast-grep"
                    fi
                    echo "ast-grep installed successfully to $BIN_DIR/ast-grep"
                else
                    echo "Warning: Failed to download ast-grep. Continuing setup without ast-grep."
                fi
            else
                echo "Warning: Could not resolve latest ast-grep download URL (offline or rate-limited). Continuing setup without ast-grep."
            fi
        fi
    else
        echo "ast-grep is already installed."
    fi

    echo "Setting up ctags..."
    if ! command -v ctags >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            echo "Detected apt-get. Installing universal-ctags..."
            sudo apt-get update -y
            sudo apt-get install -y universal-ctags
        elif command -v pacman >/dev/null 2>&1; then
            echo "Detected pacman. Installing universal-ctags..."
            sudo pacman -Sy --noconfirm universal-ctags
        else
            echo "Could not detect apt-get or pacman. Please install universal-ctags manually."
        fi
    else
        echo "ctags is already installed."
    fi

    SANDBOX_SOURCE_DIR=""
    UNINSTALL_SOURCE=""

    if [ $LOCAL_MODE -eq 1 ]; then
        REPO_ROOT=""
        if [ -f "./go.mod" ] && [ -d "./cmd/loa" ]; then
            REPO_ROOT="$(pwd)"
        elif [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/../go.mod" ] && [ -d "$SCRIPT_DIR/../cmd/loa" ]; then
            REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
        else
            echo "Error: --local mode requires a Loa source checkout containing go.mod and cmd/loa."
            echo "If you extracted a prebuilt release archive, run setup.sh without --local."
            exit 1
        fi

        echo "Building Loa from source (--local mode)..."
        # Compile llama-go bindings
        LLAMA_GO_VER=$(cd "$REPO_ROOT" && go list -m -f '{{.Version}}' github.com/liminalpurple/llama-go)
        if [ -n "$LLAMA_GO_VER" ]; then
            echo "Compiling local embedding C++ bindings..."
            TMP_LLAMA_DIR=$(mktemp -d)
            TMP_DIRS+=("$TMP_LLAMA_DIR")
            LLAMA_GO_COMMIT=$(echo "$LLAMA_GO_VER" | awk -F'-' '{print $NF}')
            git clone https://github.com/liminalpurple/llama-go.git "$TMP_LLAMA_DIR" >/dev/null 2>&1
            (cd "$TMP_LLAMA_DIR" && git checkout "$LLAMA_GO_COMMIT" >/dev/null 2>&1 && git submodule update --init --recursive >/dev/null 2>&1 && sed -i 's/cmake \.\.\/llama\.cpp/cmake ..\/llama.cpp -DLLAMA_OPENSSL=OFF/g' Makefile && CMAKE_BUILD_PARALLEL_LEVEL=$(nproc 2>/dev/null || echo 2) make libbinding.a >/dev/null 2>&1) || echo "Warning: Binding compilation may have failed."
            export C_INCLUDE_PATH="$TMP_LLAMA_DIR"
            export LIBRARY_PATH="$TMP_LLAMA_DIR"
        fi

        (cd "$REPO_ROOT" && go build -tags localembed -o "$BIN_DIR/loa" ./cmd/loa)
        echo "Loa compiled successfully to $BIN_DIR/loa"

        SANDBOX_SOURCE_DIR="$REPO_ROOT/sandbox"
        UNINSTALL_SOURCE="$REPO_ROOT/scripts/uninstall.sh"
    elif [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/loa" ] && [ -d "$SCRIPT_DIR/sandbox" ]; then
        echo "Detected bundled Loa release in $SCRIPT_DIR. Installing local binary..."
        BUNDLE_ARCH=$(detect_elf_arch "$SCRIPT_DIR/loa")
        if [ -n "$BUNDLE_ARCH" ] && [ "$BUNDLE_ARCH" != "$LOA_ARCH" ]; then
            echo "Error: Bundled binary at $SCRIPT_DIR/loa is '$BUNDLE_ARCH', but this machine is '$LOA_ARCH'."
            echo "Please download loa-linux-$LOA_ARCH.tar.gz instead."
            exit 1
        fi

        cp "$SCRIPT_DIR/loa" "$BIN_DIR/loa"
        chmod +x "$BIN_DIR/loa"
        echo "Loa installed successfully to $BIN_DIR/loa"

        SANDBOX_SOURCE_DIR="$SCRIPT_DIR/sandbox"
        if [ -f "$SCRIPT_DIR/uninstall.sh" ]; then
            UNINSTALL_SOURCE="$SCRIPT_DIR/uninstall.sh"
        fi
    else
        echo "Downloading latest Loa release for $LOA_ARCH..."
        RELEASE_URL="https://github.com/laughingmandev/loa/releases/latest/download/loa-linux-$LOA_ARCH.tar.gz"

        TMP_DIR=$(mktemp -d)
        TMP_DIRS+=("$TMP_DIR")

        if download_file "$RELEASE_URL" "$TMP_DIR/loa.tar.gz"; then
            tar -xzf "$TMP_DIR/loa.tar.gz" -C "$TMP_DIR"

            cp "$TMP_DIR/loa" "$BIN_DIR/loa"
            chmod +x "$BIN_DIR/loa"
            echo "Loa downloaded successfully to $BIN_DIR/loa"

            SANDBOX_SOURCE_DIR="$TMP_DIR/sandbox"
            if [ -f "$TMP_DIR/uninstall.sh" ]; then
                UNINSTALL_SOURCE="$TMP_DIR/uninstall.sh"
            fi
        else
            echo "Failed to fetch release from $RELEASE_URL"
            echo "The repository might not have active releases yet."
            echo "Please use 'bash scripts/setup.sh --local' to build from source."
            exit 1
        fi
    fi

    if [ -n "$UNINSTALL_SOURCE" ] && [ -f "$UNINSTALL_SOURCE" ]; then
        cp "$UNINSTALL_SOURCE" "$HOME/.loa/uninstall.sh"
        chmod +x "$HOME/.loa/uninstall.sh"
        echo "Uninstaller installed to $HOME/.loa/uninstall.sh"
    fi

    echo "Setting up path configuration for Loa..."
    LOA_BIN="$BIN_DIR/loa"

    if [ -f "$LOA_BIN" ]; then
        if [ -d "$HOME/.local/bin" ] && [ -w "$HOME/.local/bin" ]; then
            echo "Found ~/.local/bin. Symlinking loa..."
            ln -sf "$LOA_BIN" "$HOME/.local/bin/loa"
            echo "Successfully linked loa to ~/.local/bin/loa"
        elif [ -d "$HOME/bin" ] && [ -w "$HOME/bin" ]; then
            echo "Found ~/bin. Symlinking loa..."
            ln -sf "$LOA_BIN" "$HOME/bin/loa"
            echo "Successfully linked loa to ~/bin/loa"
        else
            echo "Warning: Could not find a standard user bin directory (~/.local/bin or ~/bin)."
            echo "The 'loa' executable is located at: $LOA_BIN"
            echo "Please manually add it to your PATH or copy it to a directory like /usr/local/bin."
        fi
    fi

    echo "Done setting up Loa core!"

    # Sandbox Installation Prompt
    if ! command -v docker >/dev/null 2>&1 || ! (command -v docker-compose >/dev/null 2>&1 || docker compose version >/dev/null 2>&1); then
        echo "================================================================="
        echo "WARNING: Docker and/or Docker Compose were not found on this system."
        echo "You will need to install them before you can run the loa-sandbox."
        echo "You can still complete this setup now and install Docker later."
        echo "================================================================="
    fi

    prompt_read "Would you like to install the loa-sandbox environment for safe containerized execution? (y/N) " INSTALL_SANDBOX
    if [[ "$INSTALL_SANDBOX" =~ ^[Yy]$ ]]; then
        prompt_read "Enter installation path for loa-sandbox [default: $HOME/loa-sandbox]: " SANDBOX_TARGET
        SANDBOX_TARGET=${SANDBOX_TARGET:-$HOME/loa-sandbox}

        mkdir -p "$SANDBOX_TARGET"

        if [ -n "$SANDBOX_SOURCE_DIR" ] && [ -d "$SANDBOX_SOURCE_DIR" ]; then
            cp -r "$SANDBOX_SOURCE_DIR"/. "$SANDBOX_TARGET/"
        else
            echo "Error: Sandbox files not found."
            exit 1
        fi

        chmod +x "$SANDBOX_TARGET/run.sh" "$SANDBOX_TARGET/entrypoint.sh"

        echo "Loa Sandbox installed successfully!"
        echo "To use it from anywhere, add this alias to your ~/.bashrc or ~/.zshrc:"
        echo "  alias loa-sandbox='$SANDBOX_TARGET/run.sh'"
    fi

    # Embedding Model Setup
    echo "================================================================="
    echo "=== Embedding Model Setup ==="
    echo "Loa can run text embeddings locally on your CPU."
    echo "This requires a GGUF format embedding model."
    echo "Please select a default model to download now, or skip:"
    echo "1) nomic-embed-text-v1.5 (F16, ~274MB) - General purpose, up to 8192 context"
    echo "2) mxbai-embed-large-v1 (F16, ~670MB) - High performance, 512 context"
    echo "3) Skip (I will provide my own or use an external API)"
    echo "================================================================="
    prompt_read "Select option [1-3]: " MODEL_CHOICE

    MODELS_DIR="$HOME/.loa/embedding-models"
    mkdir -p "$MODELS_DIR"

    if [ "$MODEL_CHOICE" == "1" ]; then
        echo "Downloading nomic-embed-text-v1.5.f16.gguf..."
        download_file "https://huggingface.co/nomic-ai/nomic-embed-text-v1.5-GGUF/resolve/main/nomic-embed-text-v1.5.f16.gguf" "$MODELS_DIR/nomic-embed-text-v1.5.f16.gguf" 1
        echo "Model downloaded to $MODELS_DIR/nomic-embed-text-v1.5.f16.gguf"
    elif [ "$MODEL_CHOICE" == "2" ]; then
        echo "Downloading mxbai-embed-large-v1-f16.gguf..."
        download_file "https://huggingface.co/ChristianAzinn/mxbai-embed-large-v1-gguf/resolve/main/mxbai-embed-large-v1_fp16.gguf" "$MODELS_DIR/mxbai-embed-large-v1-f16.gguf" 1
        echo "Model downloaded to $MODELS_DIR/mxbai-embed-large-v1-f16.gguf"
    else
        echo "Skipping model download. You can manually place GGUF models in $MODELS_DIR"
        echo "or configure an external API endpoint in Loa settings."
    fi

    echo "All Done!"
}

main "$@"
