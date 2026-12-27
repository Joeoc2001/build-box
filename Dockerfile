# syntax=docker/dockerfile:1

ARG PLAYWRIGHT_VERSION=1.65.0
FROM mcr.microsoft.com/playwright:v${PLAYWRIGHT_VERSION}-resolute AS playwright-browsers

FROM ubuntu:26.04 AS base

ENV DEBIAN_FRONTEND=noninteractive

# -- Layer 1: System packages (changes rarely) --------------------------
# Using --no-install-recommends to keep the layer small.
# Split from external-repo packages so a NodeSource or Docker version
# bump doesn't invalidate the base apt layer.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    dpkg --add-architecture arm64 \
    && if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
         sed -i '/^Types:/a Architectures: amd64' /etc/apt/sources.list.d/ubuntu.sources; \
       elif [ -f /etc/apt/sources.list ]; then \
         sed -i 's|^deb http|deb [arch=amd64] http|' /etc/apt/sources.list; \
       fi \
    && printf '%s\n' \
       "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports resolute main restricted universe multiverse" \
       "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports resolute-updates main restricted universe multiverse" \
       "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports resolute-security main restricted universe multiverse" \
       "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports resolute-backports main restricted universe multiverse" \
       > /etc/apt/sources.list.d/arm64-ports.list \
    && apt-get update && apt-get install -y --no-install-recommends \
    curl wget git jq ripgrep unzip ca-certificates gnupg xdg-utils ffmpeg \
    build-essential g++ cmake make pkg-config clang mold lld \
    python3 python3-jinja2 python3-pip python3-venv \
    openjdk-21-jdk-headless \
    libx11-dev libasound2-dev libudev-dev libssl-dev libwayland-dev \
    libssl-dev:arm64 libudev-dev:arm64 libwayland-dev:arm64

# -- Layer 2: External apt repos + packages (NodeSource, Docker, GH CLI) -
ARG NODE_MAJOR
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash - \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu resolute stable" > /etc/apt/sources.list.d/docker.list \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | gpg --dearmor -o /usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends nodejs docker-ce-cli gh

# -- Layer 2b: NVIDIA CUDA userspace for GPU passthrough -----------------
# Kernel drivers are provided by the host and mounted by nvidia-container-runtime.
# NVIDIA_DRIVER_CAPABILITIES picks which parts of the driver it mounts: Vulkan
# and OpenGL come with "graphics". (A host that uses CDI ignores it and mounts
# whatever its CDI spec lists.)
# cuda-compat is left out on purpose. It is a second copy of the driver's
# libcuda, for running this CUDA version on an older driver, and does not support
# GeForce cards: there it hides the working libcuda and breaks CUDA.
ARG CUDA_VERSION=13-5
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    wget -qO /tmp/cuda-keyring.deb "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2604/x86_64/cuda-keyring_1.1-1_all.deb" \
    && dpkg -i /tmp/cuda-keyring.deb \
    && rm /tmp/cuda-keyring.deb \
    && apt-get update && apt-get install -y --no-install-recommends \
    "cuda-toolkit-${CUDA_VERSION}" \
    && CUDA_DOTTED="$(printf '%s' "${CUDA_VERSION}" | tr '-' '.')" \
    && ln -sfn "/usr/local/cuda-${CUDA_DOTTED}" /usr/local/cuda

ENV CUDA_HOME=/usr/local/cuda
ENV PATH="${CUDA_HOME}/bin:${PATH}"
# No trailing colon: it would add the current directory to the search path.
ENV LD_LIBRARY_PATH="${CUDA_HOME}/lib64"
ENV NVIDIA_VISIBLE_DEVICES=all
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics

# -- Layer 2c: Graphics (Vulkan and X11) ---------------------------------
# What a windowed Vulkan app such as a Bevy game needs at runtime. Most of
# these are opened by name while the app runs, so a missing one breaks the app
# rather than its build.
#   - The host's NVIDIA driver needs libEGL and libXext from here.
#   - Where that driver is absent or does not work, Vulkan silently falls back
#     to Mesa's software renderer (llvmpipe). Setting VK_DRIVER_FILES to the
#     driver's nvidia_icd.json makes apps fail instead. `vulkaninfo --summary`
#     shows what they are offered.
#   - winit opens the X11 libraries (libxrandr2: older versions only) and needs
#     an X display: xvfb-run when headless.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
    libvulkan1 mesa-vulkan-drivers vulkan-tools \
    libgl1 libegl1 libxext6 \
    libx11-6 libx11-xcb1 libxcursor1 libxi6 libxrandr2 libxkbcommon-x11-0 \
    xvfb xauth

# -- Layer 3: Playwright CLI ---------------------------------------------
# Other npm globals are installed in the final stage so that frequent
# releases of those packages don't invalidate every layer below this one.
ARG PLAYWRIGHT_VERSION
RUN npm install -g "playwright@${PLAYWRIGHT_VERSION}" \
    && ln -sfn /usr/lib/node_modules /node_modules

# Install full Playwright OS dependencies (Chromium/Firefox/WebKit).
RUN playwright install-deps

# -- Layer 3b: Playwright browsers ---------------------------------------
ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
COPY --from=playwright-browsers /ms-playwright/ /ms-playwright/

# -- Layer 4: GitLab CLI -------------------------------------------------
ARG GLAB_VERSION
RUN curl -fsSL "https://gitlab.com/gitlab-org/cli/-/releases/v${GLAB_VERSION}/downloads/glab_${GLAB_VERSION}_linux_amd64.tar.gz" | tar -xz -C /tmp \
    && mv /tmp/bin/glab /usr/local/bin/ \
    && rm -rf /tmp/bin

# -- Layer 5: sccache ----------------------------------------------------
ARG SCCACHE_VERSION
RUN curl -fsSL "https://github.com/mozilla/sccache/releases/download/v${SCCACHE_VERSION}/sccache-v${SCCACHE_VERSION}-x86_64-unknown-linux-musl.tar.gz" | tar -xz -C /tmp \
    && mv /tmp/sccache-v${SCCACHE_VERSION}-x86_64-unknown-linux-musl/sccache /usr/local/bin/ \
    && rm -rf /tmp/sccache-*

# -- Layer 5b: crane -----------------------------------------------------
ARG CRANE_VERSION
RUN curl -fsSL "https://github.com/google/go-containerregistry/releases/download/v${CRANE_VERSION}/go-containerregistry_Linux_x86_64.tar.gz" \
    | tar -xz -C /usr/local/bin crane

ENV PATH="/usr/local/bin:${PATH}"

# -- Layer 6: Go ---------------------------------------------------------
ARG GO_VERSION
RUN curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" | tar -C /usr/local -xz
ENV PATH="/usr/local/go/bin:${PATH}"

# -- Layer 7: Rust toolchains + wasm targets -----------------------------
ARG RUST_STABLE_VERSION

ENV RUSTUP_HOME="/usr/local/rustup" \
    CARGO_HOME="/usr/local/cargo"
ENV PATH="/usr/local/cargo/bin:${PATH}"

RUN mkdir -p /usr/local/cargo \
    && printf '[target.x86_64-unknown-linux-gnu]\nlinker = "clang"\nrustflags = ["-C", "link-arg=-fuse-ld=mold"]\n' > /usr/local/cargo/config.toml

# The pinned nightly is the one published on the stable release's date.
# Nightlies are occasionally skipped, so fall back to the closest
# earlier day that has one.
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain none \
    && rustup set auto-self-update disable \
    && RUST_STABLE_DATE="$(curl -fsSL "https://static.rust-lang.org/dist/channel-rust-${RUST_STABLE_VERSION}.toml" | sed -n 's/^date = "\([0-9-]*\)"$/\1/p')" \
    && test -n "${RUST_STABLE_DATE}" \
    && RUST_NIGHTLY_DATE="" \
    && for back in 0 1 2 3 4 5 6 7; do \
         candidate="$(date -u -d "${RUST_STABLE_DATE} - ${back} days" +%Y-%m-%d)"; \
         if curl -fsSL -o /dev/null "https://static.rust-lang.org/dist/${candidate}/channel-rust-nightly.toml"; then \
           RUST_NIGHTLY_DATE="${candidate}"; break; \
         fi; \
       done \
    && test -n "${RUST_NIGHTLY_DATE}" \
    && RUST_NIGHTLY_TOOLCHAIN="nightly-${RUST_NIGHTLY_DATE}" \
    && rustup toolchain install "${RUST_NIGHTLY_TOOLCHAIN}" \
    && RUST_HOST_TRIPLE="$(rustc +"${RUST_NIGHTLY_TOOLCHAIN}" -vV | sed -n 's/^host: //p')" \
    && rustup component add rust-src --toolchain "${RUST_NIGHTLY_TOOLCHAIN}" \
    && rustup target add wasm32-unknown-unknown --toolchain "${RUST_NIGHTLY_TOOLCHAIN}" \
    && rustup target add aarch64-unknown-linux-gnu --toolchain "${RUST_NIGHTLY_TOOLCHAIN}" \
    && rustup target add aarch64-unknown-linux-musl --toolchain "${RUST_NIGHTLY_TOOLCHAIN}" \
    && rustup toolchain link pinned-nightly "${RUSTUP_HOME}/toolchains/${RUST_NIGHTLY_TOOLCHAIN}-${RUST_HOST_TRIPLE}" \
    && DYNLINT_DATE="2026-05-28" \
    && rustup toolchain install "nightly-${DYNLINT_DATE}" -c rust-src -c rustc-dev -c llvm-tools-preview

ENV RUSTUP_TOOLCHAIN="pinned-nightly"

ENV PKG_CONFIG_ALLOW_CROSS=1 \
    PKG_CONFIG_aarch64_unknown_linux_gnu=pkg-config \
    PKG_CONFIG_PATH_aarch64_unknown_linux_gnu=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig \
    PKG_CONFIG_SYSROOT_DIR_aarch64_unknown_linux_gnu=/ \
    CFLAGS_aarch64_unknown_linux_gnu=-I/usr/include/aarch64-linux-gnu \
    CXXFLAGS_aarch64_unknown_linux_gnu=-I/usr/include/aarch64-linux-gnu \
    BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_gnu=--sysroot=/\ -I/usr/include/aarch64-linux-gnu

# -- Layer 7b: Zig + cargo-zigbuild for arm64 cross-compilation ----------
# Zig bundles the cross-compiler and linker, but crates that probe
# system libraries still need arm64 pkg-config metadata from apt.
ARG ZIG_VERSION
RUN curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" | tar -xJ -C /opt \
    && ln -s /opt/zig-x86_64-linux-${ZIG_VERSION}/zig /usr/local/bin/zig

# -- Stage: build Rust CLI tools that lack pre-built binaries ------------
FROM base AS rust-tools

# Versions are resolved by scripts/build-with-latest-versions.sh so this
# layer rebuilds whenever any of these crates publishes a new release.
# cargo-dylint/dylint-link stay pinned: they must match the DYNLINT_DATE
# nightly installed above (see the lint library's dylint_linting version).
ARG TWIGGY_VERSION
ARG CARGO_SWEEP_VERSION
ARG WASM_BINDGEN_VERSION
ARG CARGO_INSTA_VERSION
RUN --mount=type=cache,target=/usr/local/cargo/registry,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/git,sharing=locked \
    cargo install "twiggy@${TWIGGY_VERSION}" "cargo-sweep@${CARGO_SWEEP_VERSION}" "wasm-bindgen-cli@${WASM_BINDGEN_VERSION}" "cargo-insta@${CARGO_INSTA_VERSION}" cargo-dylint@6.0.3 dylint-link@6.0.3 \
    && mkdir /cargo-bin \
    && cp /usr/local/cargo/bin/twiggy /usr/local/cargo/bin/cargo-sweep /usr/local/cargo/bin/cargo-insta /usr/local/cargo/bin/wasm-bindgen /usr/local/cargo/bin/wasm-bindgen-test-runner /usr/local/cargo/bin/wasm2es6js /usr/local/cargo/bin/cargo-dylint /usr/local/cargo/bin/dylint-link /cargo-bin/

# -- Stage: build Vinegar (Roblox Studio bootstrapper) -------------------
# Roblox Studio has no Linux build; Vinegar runs it under its own Wine
# build. Vinegar only publishes source and a Flatpak, so build it here.
FROM base AS vinegar

ARG VINEGAR_VERSION
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    --mount=type=cache,target=/root/go/pkg/mod,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
    libvulkan-dev libglib2.0-dev-bin gettext \
    && git clone --depth 1 --branch "v${VINEGAR_VERSION}" https://github.com/vinegarhq/vinegar.git /tmp/vinegar \
    && make -C /tmp/vinegar install DESTDIR=/vinegar-root

# -- Stage: build wgslc (WebKit's WGSL compiler) -------------------------
# WebKit doesn't publish wgslc, so build it here. Upstream's CMake links it
# to all of JavaScriptCore, but it only uses WTF, WebKit's base library.
# Replacing Source/CMakeLists.txt with just those parts, and an alias in
# JavaScriptCore's place, saves compiling a whole JavaScript engine.
FROM base AS wgslc

# In its own step because the apt cache stays locked until a step ends, and
# other stages would wait for the whole compile.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
    ninja-build ruby libicu-dev

# ENABLE_STATIC_JSC also makes WTF a static library, which wgslc needs in
# order to link it through the alias.
ARG WEBKITGTK_VERSION
RUN git clone --depth 1 --filter=blob:none --sparse --branch "webkitgtk-${WEBKITGTK_VERSION}" https://github.com/WebKit/WebKit.git /tmp/webkit \
    && git -C /tmp/webkit sparse-checkout set Source/bmalloc Source/cmake Source/WTF Source/WebGPU/WGSL Tools/Scripts \
    && printf '%s\n' \
       'add_subdirectory(bmalloc)' \
       'add_subdirectory(WTF)' \
       'add_library(JavaScriptCore INTERFACE)' \
       'target_link_libraries(JavaScriptCore INTERFACE WebKit::WTF)' \
       'add_library(WebKit::JavaScriptCore ALIAS JavaScriptCore)' \
       'add_subdirectory(WebGPU/WGSL)' \
       > /tmp/webkit/Source/CMakeLists.txt \
    && cmake -S /tmp/webkit -B /tmp/webkit/build -G Ninja \
       -DCMAKE_BUILD_TYPE=Release \
       -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
       -DPORT=JSCOnly -DENABLE_STATIC_JSC=ON -DENABLE_TOOLS=OFF \
    && ninja -C /tmp/webkit/build wgslc \
    && mv /tmp/webkit/build/bin/wgslc /usr/local/bin/ \
    && rm -rf /tmp/webkit

# -- Final stage ----------------------------------------------------------
FROM base

COPY --from=rust-tools /cargo-bin/* /usr/local/cargo/bin/

ARG WASM_PACK_VERSION
RUN curl -fsSL "https://github.com/wasm-bindgen/wasm-pack/releases/download/v${WASM_PACK_VERSION}/wasm-pack-v${WASM_PACK_VERSION}-x86_64-unknown-linux-musl.tar.gz" \
       | tar -xz --strip-components=1 -C /usr/local/cargo/bin/ \
         "wasm-pack-v${WASM_PACK_VERSION}-x86_64-unknown-linux-musl/wasm-pack"

ARG BINARYEN_VERSION
RUN curl -fsSL "https://github.com/WebAssembly/binaryen/releases/download/version_${BINARYEN_VERSION}/binaryen-version_${BINARYEN_VERSION}-x86_64-linux.tar.gz" \
       | tar -xz --strip-components=1 -C /usr/local/ \
          "binaryen-version_${BINARYEN_VERSION}/bin/wasm-opt"

COPY scripts/cargo-zigbuild-wrapper.sh /tmp/cargo-zigbuild-wrapper.sh

ARG CARGO_ZIGBUILD_VERSION
RUN curl -fsSL "https://github.com/rust-cross/cargo-zigbuild/releases/download/v${CARGO_ZIGBUILD_VERSION}/cargo-zigbuild-x86_64-unknown-linux-gnu.tar.xz" \
       | tar -xJ --strip-components=1 -C /usr/local/cargo/bin/ \
         "cargo-zigbuild-x86_64-unknown-linux-gnu/cargo-zigbuild" \
    && mv /usr/local/cargo/bin/cargo-zigbuild /usr/local/cargo/bin/cargo-zigbuild-bin \
    && install -m 0755 /tmp/cargo-zigbuild-wrapper.sh /usr/local/cargo/bin/cargo-zigbuild

ARG CARGO_NEXTEST_VERSION
RUN curl -fsSL "https://github.com/nextest-rs/nextest/releases/download/cargo-nextest-${CARGO_NEXTEST_VERSION}/cargo-nextest-${CARGO_NEXTEST_VERSION}-x86_64-unknown-linux-gnu.tar.gz" \
       | tar -xz -C /usr/local/cargo/bin/ cargo-nextest

# -- Layer 7c: Roblox tooling --------------------------------------------
# Rojo syncs a filesystem project into Roblox; wasm2luau (Wasynth)
# translates WebAssembly modules into Luau source.
ARG ROJO_VERSION
RUN curl -fsSL "https://github.com/rojo-rbx/rojo/releases/download/v${ROJO_VERSION}/rojo-${ROJO_VERSION}-linux-x86_64.zip" -o /tmp/rojo.zip \
    && unzip -q /tmp/rojo.zip rojo -d /usr/local/bin \
    && chmod 0755 /usr/local/bin/rojo \
    && rm /tmp/rojo.zip

ARG WASYNTH_VERSION
RUN curl -fsSL "https://github.com/Rerumu/Wasynth/releases/download/v${WASYNTH_VERSION}/wasm2luau" -o /usr/local/bin/wasm2luau \
    && chmod 0755 /usr/local/bin/wasm2luau

# Luau tooling: the reference CLI (luau, luau-analyze, luau-ast,
# luau-compile), the language server, the StyLua formatter and the
# selene linter.
ARG LUAU_VERSION
ARG LUAU_LSP_VERSION
ARG STYLUA_VERSION
ARG SELENE_VERSION
RUN for url in \
      "https://github.com/luau-lang/luau/releases/download/${LUAU_VERSION}/luau-ubuntu.zip" \
      "https://github.com/JohnnyMorganz/luau-lsp/releases/download/${LUAU_LSP_VERSION}/luau-lsp-linux-x86_64.zip" \
      "https://github.com/JohnnyMorganz/StyLua/releases/download/v${STYLUA_VERSION}/stylua-linux-x86_64.zip" \
      "https://github.com/Kampfkarren/selene/releases/download/${SELENE_VERSION}/selene-${SELENE_VERSION}-linux.zip"; do \
      curl -fsSL "${url}" -o /tmp/luau-tool.zip \
      && unzip -q -o /tmp/luau-tool.zip -d /usr/local/bin \
      || exit 1; \
    done \
    && rm /tmp/luau-tool.zip \
    && chmod 0755 /usr/local/bin/luau /usr/local/bin/luau-analyze /usr/local/bin/luau-ast /usr/local/bin/luau-compile \
       /usr/local/bin/luau-lsp /usr/local/bin/stylua /usr/local/bin/selene

# -- Layer 7d: Roblox Studio (via Vinegar) -------------------------------
# Vinegar loads GTK4/libadwaita at runtime and drives Wine, which needs
# Vulkan and an X display (both from Layer 2c). Wine and Studio itself are
# not baked in: Studio updates weekly and Vinegar downloads both into
# $XDG_DATA_HOME/vinegar on the first `xvfb-run vinegar run`.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
    libgtk-4-1 libadwaita-1-0 libgnutls30t64
COPY --from=vinegar /vinegar-root/ /

# -- Layer 7e: wgslc -----------------------------------------------------
# Checks a WGSL shader with WebKit's compiler, the one behind Safari's
# WebGPU. --dump-generated-code also prints the Metal source it produces.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends libicu78
COPY --from=wgslc /usr/local/bin/wgslc /usr/local/bin/

# -- Layer 8: AWS CLI ----------------------------------------------------
ARG AWS_CLI_VERSION
RUN curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWS_CLI_VERSION}.zip" -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp \
    && /tmp/aws/install \
    && rm -rf /tmp/aws /tmp/awscliv2.zip

# -- Layer 9: npm globals ------------------------------------------------
ARG YARN_VERSION
ARG ESBUILD_VERSION
ARG TYPESCRIPT_VERSION
ARG PRETTIER_VERSION
RUN npm install -g \
    "yarn@${YARN_VERSION}" \
    "esbuild@${ESBUILD_VERSION}" \
    "typescript@${TYPESCRIPT_VERSION}" \
    "prettier@${PRETTIER_VERSION}" \
    && npm cache clean --force

# -- Layer 10: OS security patches ---------------------------------------
# The apt layers above are cached until the base image or a pinned
# version changes. PATCH_DATE changes every day, so this cheap layer
# picks up Ubuntu/NodeSource/Docker/gh/CUDA patch releases on each
# scheduled build without rebuilding everything above it.
ARG PATCH_DATE
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    echo "Applying patches as of ${PATCH_DATE}" \
    && apt-get update \
    && apt-get upgrade -y --no-install-recommends
