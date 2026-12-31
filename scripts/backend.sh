#!/usr/bin/env bash
# 由构建和测试入口共用。优先使用本工作区的独立工具链，不改 shell 配置。
rust_command() {
  local toolchain="$ROOT_DIR/.build/toolchain"
  (
    if [[ -x "$toolchain/cargo/bin/cargo" ]]; then
      export CARGO_HOME="$toolchain/cargo" RUSTUP_HOME="$toolchain/rustup"
      export PATH="$CARGO_HOME/bin:$PATH"
    fi
    export CARGO_TARGET_DIR="$ROOT_DIR/.build/rust"
    cd "$ROOT_DIR/backend-rs"
    cargo "$@" --locked
  )
}

build_backend() {
  case "${JUNIMO_BACKEND:-rust}" in
    rust)
      rust_command build --release
      cp "$ROOT_DIR/.build/rust/release/junimo-backend" "$1"
      ;;
    go) go build -o "$1" "$ROOT_DIR/backend/cmd/junimo-backend" ;;
    *) echo 'JUNIMO_BACKEND must be rust or go' >&2; return 2 ;;
  esac
}
