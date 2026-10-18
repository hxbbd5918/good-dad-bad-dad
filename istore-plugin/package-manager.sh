#!/bin/sh
# Installer-only helpers. An optional filesystem prefix is used by offline tests.
ns_pm_find() {
    local prefix="$1" name="$2" path
    for path in /sbin /usr/sbin /bin /usr/bin; do
        if [ -x "$prefix$path/$name" ]; then
            printf '%s\n' "$prefix$path/$name"
            return 0
        fi
    done
    [ -n "$prefix" ] || command -v "$name" 2>/dev/null
}

ns_pm_detect() {
    local prefix="${1:-}" apk_bin opkg_bin
    apk_bin=$(ns_pm_find "$prefix" apk) || apk_bin=''
    opkg_bin=$(ns_pm_find "$prefix" opkg) || opkg_bin=''
    NS_PM_KIND=''; NS_PM_BIN=''
    # Follow the native package database, not the name of iStore's is-opkg wrapper.
    if [ -s "$prefix/etc/apk/arch" ]; then
        [ -n "$apk_bin" ] || { echo '检测到 APK 数据库，但找不到系统 apk 程序。请检查系统包管理器是否完整。' >&2; return 1; }
        NS_PM_KIND=apk; NS_PM_BIN="$apk_bin"
    elif [ -f "$prefix/usr/lib/opkg/status" ] && [ -n "$opkg_bin" ]; then
        NS_PM_KIND=opkg; NS_PM_BIN="$opkg_bin"
    elif [ -n "$apk_bin" ]; then
        NS_PM_KIND=apk; NS_PM_BIN="$apk_bin"
    elif [ -n "$opkg_bin" ]; then
        NS_PM_KIND=opkg; NS_PM_BIN="$opkg_bin"
    else
        echo '未找到系统 APK 或 OPKG 包管理器，未修改插件文件。请复制安装日志便于排查。' >&2
        return 1
    fi
    printf '识别到包管理器：%s（%s）。\n' "$NS_PM_KIND" "$NS_PM_BIN"
}

ns_pm_installed() {
    if [ "$NS_PM_KIND" = apk ]; then
        "$NS_PM_BIN" --repositories-file /dev/null info -e "$1" >/dev/null 2>&1
    else
        "$NS_PM_BIN" status "$1" 2>/dev/null | grep -Eq '^Status: .* installed$'
    fi
}

ns_pm_add() {
    if [ "$NS_PM_KIND" = apk ]; then "$NS_PM_BIN" add "$@"
    else "$NS_PM_BIN" install "$@"; fi
}

ns_pm_ensure() {
    local package missing=''
    for package in "$@"; do
        if ! ns_pm_installed "$package"; then missing="${missing}${missing:+ }$package"; fi
    done
    if [ -z "$missing" ]; then
        echo '运行依赖已齐全，跳过下载。'
        return 0
    fi
    echo "需要安装的依赖：$missing"
    # Names come only from the fixed dependency list in install.sh.
    set -- $missing
    if ! ns_pm_add "$@"; then
        echo '刷新本机软件源后重试……'
        "$NS_PM_BIN" update || { echo '软件源刷新失败，未部署插件。请检查路由器联网及本机软件源。' >&2; return 1; }
        ns_pm_add "$@" || { echo '依赖安装失败，请检查固件源与当前内核是否匹配。本安装器不会强制安装不匹配的内核模块。' >&2; return 1; }
    fi
    for package in "$@"; do
        ns_pm_installed "$package" || { echo "依赖安装后仍未检测到：$package，未部署插件。" >&2; return 1; }
    done
}
