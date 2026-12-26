#!/usr/bin/env bash
#
# local/build.sh — guarded source builds for the tools that cannot be
# shipped as single upstream binaries: zsh, tmux and tree-sitter-cli.
# A build only happens when the system copy is absent or older than the
# minimum — every distro this repo targets passes the zsh/tmux guards,
# so existing machines never rebuild those:
#
#   zsh             5.9.2   min 5.8    (Ubuntu 22.04/24.04 and RHEL 9 pass)
#   tmux            3.5a    min 3.2a   (same)
#   tree-sitter-cli 0.27.0  min 0.26.1 (only when nvim exists — see below)
#
# Dependency chain, each step built into ~/.local only when missing:
#
#   pkgconf 3.0.7          if pkg-config is absent (tmux's configure
#                          requires it; the tarball still ships autotools)
#   ncurses 6.6            if the headers are absent (STATIC: --without-shared)
#   libevent 2.1.13-stable if the headers are absent (STATIC: --disable-shared)
#   tmux 3.5a, zsh 5.9.2
#
# tree-sitter-cli is in a different position: nvim-treesitter (main
# branch) drives every parser install through the tree-sitter CLI and
# requires >= 0.26.1 — and every official prebuilt since 0.26.1 is built
# on ubuntu-24.04 runners (GLIBC >= 2.35), which dies on RHEL 9's glibc
# 2.34 with "version 'GLIBC_2.39' not found". Same baseline trap as the
# LLVM pin in local/prefix.sh; same answer: build from source. Rustup
# (minimal profile, ~/.cargo + ~/.rustup, --no-modify-path) supplies
# cargo when the system has none — the nvm precedent: outside ~/.local,
# presence is the idempotency. Built only when nvim is installed; a
# machine without an editor never pays for it.
#
# ncurses and libevent are deliberately built static-only: tmux and zsh
# then embed their dependencies and never need LD_LIBRARY_PATH to run.
# libevent is configured --disable-openssl for the same reason — tmux
# does not use it and system openssl headers may be absent.
#
# Compiler: system gcc if present, else the clang of the local LLVM
# prefix, else system clang; with none, or without make, this layer WARNs
# and exits — the tarball layers above need no compiler at all.
#
# chsh is out of scope (it needs root): tmux already pins default-shell,
# and terminals launch zsh from PATH, where ~/.local/bin leads.
#
# Gate: local-build, over this file (the pins live here).
# Failure policy: WARN and move on; one failed build never blocks the rest.

# shellcheck disable=SC2153    # LOCAL_BIN/LOCAL_OPT are set by lib.sh below
set -u

if [ "$(uname -s)" = "Darwin" ]; then
    exit 0
fi

LOCAL_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=/dev/null  # lib.sh is linted on its own
. "$LOCAL_DIR/lib.sh"
# shellcheck source=/dev/null  # gate.sh is linted on its own
. "$LOCAL_DIR/../script/gate.sh"

PREFIX="$HOME/.local"
JOBS="$(nproc 2>/dev/null || echo 2)"

# Version pins.
ZSH_VER="5.9.2"
ZSH_MIN="5.8"
TMUX_VER="3.5a"
TMUX_MIN="3.2a"
TS_VER="0.27.0"
TS_MIN="0.26.1"
RUST_TOOLCHAIN="1.92.0"
PKGCONF_VER="3.0.7"
NCURSES_VER="6.6"
LIBEVENT_VER="2.1.13-stable"

# --- Toolchain probe -----------------------------------------------------------

select_compiler() {
    if command -v gcc >/dev/null 2>&1; then
        CC="$(command -v gcc)"
        CXX="$(command -v g++ 2>/dev/null || echo "$CC")"
    elif [ -x "$LOCAL_BIN/clang" ]; then
        CC="$LOCAL_BIN/clang"
        CXX="$LOCAL_BIN/clang++"
    elif command -v clang >/dev/null 2>&1; then
        CC="$(command -v clang)"
        CXX="$(command -v clang++)"
    else
        return 1
    fi
    export CC CXX
    # ncurses --enable-widec installs its headers under include/ncursesw/,
    # not include/ — tmux's and zsh's configure look for plain <curses.h>/
    # <ncurses.h>, so both -I paths must reach every build (and the
    # have_header guard below, which shares CPPFLAGS).
    export CPPFLAGS="-I$PREFIX/include -I$PREFIX/include/ncursesw ${CPPFLAGS:-}"
    export LDFLAGS="-L$PREFIX/lib ${LDFLAGS:-}"
    export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$PREFIX/share/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    echo "local: builds use CC=$CC"
}

# --- Generic source build ------------------------------------------------------

build_source() {  # build_source <name> <urls> <tarball> <srcdir> [configure args...]
    # <urls>: one URL, or several separated by spaces, tried in order.
    name="$1" urls="$2" tball="$3" src="$4"
    shift 4
    tmp="$(mktemp -d 2>/dev/null)" || {
        echo "WARN: local: $name: mktemp failed"
        return 1
    }
    echo "local: $name: downloading ${tball}"
    fetched=0
    for url in $urls; do
        if fetch "$url" "$tmp/$tball"; then fetched=1; break; fi
        echo "local: $name: not available at $url"
    done
    if [ "$fetched" -eq 0 ]; then
        echo "WARN: local: $name: download failed"
        rm -rf "$tmp"
        return 1
    fi
    if ! extract "$tmp/$tball" "$tmp/x" || [ ! -d "$tmp/x/$src" ]; then
        echo "WARN: local: $name: extraction failed"
        rm -rf "$tmp"
        return 1
    fi
    echo "local: $name: configuring + building (-j$JOBS, a few minutes)"
    if (cd "$tmp/x/$src" \
        && ./configure --prefix="$PREFIX" "$@" >>"$tmp/build.log" 2>&1 \
        && make -s -j"$JOBS" >>"$tmp/build.log" 2>&1 \
        && make install >>"$tmp/build.log" 2>&1); then
        rm -rf "$tmp"
        echo "local: $name: installed -> $PREFIX"
        return 0
    fi
    echo "WARN: local: $name: build failed, last lines:"
    tail -5 "$tmp/build.log" 2>/dev/null | sed 's/^/WARN: local:   /'
    rm -rf "$tmp"
    return 1
}

# --- Guards --------------------------------------------------------------------

need_tool() {  # need_tool <bin> <min> <pin> — returns 0 when a build IS required
    bin="$1" min="$2" pin="$3"
    if [ -x "$LOCAL_BIN/$bin" ]; then
        cur="$(bin_version "$LOCAL_BIN/$bin")"
        if ver_ge "$cur" "$pin"; then
            echo "local: $bin: ${cur} already installed (local)"
            return 1
        fi
        echo "local: $bin: local ${cur} older than ${pin}, rebuilding"
        return 0
    fi
    if command -v "$bin" >/dev/null 2>&1; then
        cur="$(bin_version "$(command -v "$bin")")"
        if ver_ge "$cur" "$min"; then
            echo "local: $bin: system ${cur} kept"
            return 1
        fi
        echo "local: $bin: system ${cur} below ${min}, building ${pin}"
        return 0
    fi
    echo "local: $bin: not found, building ${pin}"
    return 0
}

have_header() {  # have_header <header.h> — can the compiler see it
    # $CPPFLAGS unquoted on purpose: -I flags must word-split onto the
    # command line. Calling $CC bare probes system paths only, so the
    # guard never saw the ncurses/libevent headers this layer installs
    # and rebuilt them on every run.
    # shellcheck disable=SC2086
    printf '#include <%s>\nint main(void){return 0;}\n' "$1" \
        | "$CC" -x c $CPPFLAGS - -o /dev/null >/dev/null 2>&1
}

ensure_cargo() {  # a usable cargo on PATH — system rustup's, or rustup's own
    command -v cargo >/dev/null 2>&1 && return 0
    if [ ! -x "$HOME/.cargo/bin/cargo" ]; then
        tmp="$(mktemp -d 2>/dev/null)" || {
            echo "WARN: local: tree-sitter-cli: mktemp failed"
            return 1
        }
        echo "local: rustup: installing rust ${RUST_TOOLCHAIN} (minimal profile)"
        if ! fetch "https://sh.rustup.rs" "$tmp/rustup-init.sh" \
            || ! sh "$tmp/rustup-init.sh" -y --profile minimal \
                   --default-toolchain "$RUST_TOOLCHAIN" --no-modify-path \
                   >>"$tmp/rustup.log" 2>&1; then
            echo 'WARN: local: rustup: install failed, last lines:'
            tail -5 "$tmp/rustup.log" 2>/dev/null | sed 's/^/WARN: local:   /'
            rm -rf "$tmp"
            return 1
        fi
        rm -rf "$tmp"
    fi
    # The rustup proxies resolve their toolchain from ~/.rustup on their
    # own, so symlinks keep ~/.local/bin the single userland interface.
    ln -sfn "$HOME/.cargo/bin/cargo" "$LOCAL_BIN/cargo"
    ln -sfn "$HOME/.cargo/bin/rustc" "$LOCAL_BIN/rustc"
    export PATH="$HOME/.cargo/bin:$PATH"
    return 0
}

install_tree_sitter_cli() {
    ensure_cargo || return 1
    echo "local: tree-sitter-cli: cargo install --locked (a few minutes)"
    tmp="$(mktemp -d 2>/dev/null)" || {
        echo "WARN: local: tree-sitter-cli: mktemp failed"
        return 1
    }
    if (cd "$tmp" && CARGO_TARGET_DIR="$tmp/build" \
        cargo install tree-sitter-cli --version "$TS_VER" --locked \
            --root "$PREFIX" -j"$JOBS" >>"$tmp/build.log" 2>&1); then
        rm -rf "$tmp"
        echo "local: tree-sitter-cli: installed -> $LOCAL_BIN/tree-sitter"
        return 0
    fi
    echo 'WARN: local: tree-sitter-cli: build failed, last lines:'
    tail -5 "$tmp/build.log" 2>/dev/null | sed 's/^/WARN: local:   /'
    rm -rf "$tmp"
    return 1
}

# --- The layer -------------------------------------------------------------------

run_build() {
    want_zsh=0
    want_tmux=0
    want_ts=0
    need_tool zsh "$ZSH_MIN" "$ZSH_VER" && want_zsh=1
    need_tool tmux "$TMUX_MIN" "$TMUX_VER" && want_tmux=1
    # tree-sitter-cli only serves nvim-treesitter; editor-less machines
    # never pay the rustup download for it.
    if [ -x "$LOCAL_BIN/nvim" ] || command -v nvim >/dev/null 2>&1; then
        need_tool tree-sitter "$TS_MIN" "$TS_VER" && want_ts=1
    fi
    if [ "$want_zsh" -eq 0 ] && [ "$want_tmux" -eq 0 ] && [ "$want_ts" -eq 0 ]; then
        echo 'local: nothing to build (system zsh, tmux and tree-sitter are fine)'
        return 0
    fi

    # The autotools builds (zsh/tmux and their deps) need CC + make; the
    # tree-sitter-cli build needs neither — only cargo. A missing gcc/make
    # defers (not fails) the zsh/tmux builds: the gate stays open and the
    # next run retries once the prerequisite is installed system-wide.
    failed=0
    deferred=0
    if [ "$want_zsh" -eq 1 ] || [ "$want_tmux" -eq 1 ]; then
        if ! select_compiler; then
            echo 'WARN: local: no compiler (gcc/clang) — zsh/tmux source builds skipped'
            echo 'WARN: local: hint: sudo dnf install gcc make / sudo apt-get install gcc make'
            want_zsh=0
            want_tmux=0
            deferred=1
        elif ! command -v make >/dev/null 2>&1; then
            echo 'WARN: local: make missing — zsh/tmux source builds skipped'
            want_zsh=0
            want_tmux=0
            deferred=1
        elif [ "$want_tmux" -eq 1 ] \
            && ! command -v yacc >/dev/null 2>&1 \
            && ! command -v bison >/dev/null 2>&1; then
            # tmux's configure hard-fails without a yacc even though the
            # release tarball ships a pre-generated parser.
            echo 'WARN: local: yacc/bison missing — tmux source build skipped'
            echo 'WARN: local: hint: sudo dnf install bison / sudo apt-get install bison'
            want_tmux=0
            deferred=1
        fi
    fi
    if [ "$want_zsh" -eq 0 ] && [ "$want_tmux" -eq 0 ] && [ "$want_ts" -eq 0 ]; then
        return "$deferred"
    fi

    # tmux's configure hard-requires pkg-config; pkgconf's autotools path
    # installs the pkgconf binary, alias the traditional name when absent.
    if [ "$want_tmux" -eq 1 ] && ! command -v pkg-config >/dev/null 2>&1; then
        build_source pkgconf \
            "https://distfiles.ariadne.space/pkgconf/pkgconf-$PKGCONF_VER.tar.xz" \
            "pkgconf-$PKGCONF_VER.tar.xz" "pkgconf-$PKGCONF_VER" \
            || failed=1
        command -v pkg-config >/dev/null 2>&1 \
            || ln -sfn "$PREFIX/bin/pkgconf" "$LOCAL_BIN/pkg-config"
    fi

    if [ "$want_tmux" -eq 1 ] || [ "$want_zsh" -eq 1 ]; then
        have_header "ncurses.h" || build_source ncurses \
            "https://invisible-island.net/archives/ncurses/ncurses-$NCURSES_VER.tar.gz" \
            "ncurses-$NCURSES_VER.tar.gz" "ncurses-$NCURSES_VER" \
            --enable-widec --without-shared --without-progs --without-ada --without-debug \
            || failed=1

        # tmux's configure appends -lncurses — the NARROW name — whenever it
        # finds ncurses.h, then keeps probing functions (forkpty...) with it
        # on the link line. A widec-only install ships just libncursesw.a, so
        # the unresolved -lncurses fails every later check: tmux falls back
        # to its compat forkpty, whose declaration collides with glibc's
        # pty.h and breaks the build. Alias the narrow names onto the widec
        # library (same symbols; everything compiles against the wide
        # headers anyway). Never overwrite a real narrow archive.
        for lib in ncurses curses form menu panel; do
            if [ -f "$PREFIX/lib/lib${lib}w.a" ] && [ ! -e "$PREFIX/lib/lib${lib}.a" ]; then
                ln -s "lib${lib}w.a" "$PREFIX/lib/lib${lib}.a"
            fi
        done
    fi

    if [ "$want_tmux" -eq 1 ]; then
        have_header "event2/event.h" || build_source libevent \
            "https://github.com/libevent/libevent/releases/download/release-$LIBEVENT_VER/libevent-$LIBEVENT_VER.tar.gz" \
            "libevent-$LIBEVENT_VER.tar.gz" "libevent-$LIBEVENT_VER" \
            --disable-shared --disable-openssl --enable-static \
            || failed=1

        build_source tmux \
            "https://github.com/tmux/tmux/releases/download/$TMUX_VER/tmux-$TMUX_VER.tar.gz" \
            "tmux-$TMUX_VER.tar.gz" "tmux-$TMUX_VER" \
            || failed=1
    fi

    if [ "$want_zsh" -eq 1 ]; then
        # --disable-dynamic: zsh's curses.so etc. are dlopen-able modules,
        # and a shared object cannot link the non-PIC static ncurses this
        # layer builds (--without-shared). Static modules baked into the
        # zsh binary link it fine — and nothing here ever dlopens a zsh
        # module at runtime (plugins are sourced scripts).
        # Two URLs: upstream keeps only the latest release in pub/ and moves
        # the previous one to pub/old/ the day a new version ships.
        build_source zsh \
            "https://www.zsh.org/pub/zsh-$ZSH_VER.tar.xz https://www.zsh.org/pub/old/zsh-$ZSH_VER.tar.xz" \
            "zsh-$ZSH_VER.tar.xz" "zsh-$ZSH_VER" \
            --enable-multibyte --disable-dynamic \
            || failed=1
    fi

    if [ "$want_ts" -eq 1 ]; then
        install_tree_sitter_cli || failed=1
    fi

    [ "$failed" -eq 0 ] && [ "$deferred" -eq 0 ]
}

if gate local-build "$LOCAL_DIR/build.sh"; then
    if run_build; then
        gate_done local-build "$LOCAL_DIR/build.sh"
    else
        echo 'WARN: local: a source build failed — it retries on the next run'
    fi
else
    echo 'local: source builds unchanged since last success, skipped'
fi

exit 0
