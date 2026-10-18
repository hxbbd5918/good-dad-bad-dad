#!/bin/sh
# Run only by the verified self-extracting installer, on the router.
set -eu
# Web-task environments do not always include sbin in PATH.
PATH="/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH
umask 022
BASE="$1"
[ "$(id -u)" = 0 ] || { echo '安装需要 root 权限。' >&2; exit 1; }
[ -f /etc/openwrt_release ] && [ -f /www/luci-static/resources/luci.js ] || { echo '需要带 LuCI 的 iStoreOS / OpenWrt。' >&2; exit 1; }
. "$BASE/package-manager.sh"
echo "运行内核：$(uname -r)。"
ns_pm_detect || exit 1
mkdir /tmp/network-stability-install.lock 2>/dev/null || { echo '另一个安装正在执行。' >&2; exit 1; }
installed=0
cron_changed=0
control_locked=0
restore() {
    result=$?
    if [ "$result" -ne 0 ] && [ "$installed" = 1 ]; then
        echo '安装失败，正在恢复旧文件。' >&2
        while IFS= read -r file; do rm -f "/$file"; done < "$BASE/new-files"
        if [ -f "$BASE/backup.tar.gz" ]; then tar -xzf "$BASE/backup.tar.gz" -C /; fi
        [ "$cron_changed" != 1 ] || crontab -u root "$BASE/previous-cron" || :
    fi
    if [ "$control_locked" = 1 ]; then
        rm -f /tmp/network-stability/control.lock/pid
        rmdir /tmp/network-stability/control.lock
    fi
    rmdir /tmp/network-stability-install.lock
    exit "$result"
}
trap restore EXIT
trap 'exit 1' INT TERM
version=$(cat "$BASE/root/usr/share/network-stability/version")
echo "正在安装 好爸爸坏爸爸 $version……"
echo '校验插件文件……'
(cd "$BASE/root" && sha256sum -c ../files.sha256) >/dev/null

# Share the controller mutex: no save/start/uninstall may race deployment.
. "$BASE/root/usr/share/network-stability/common.sh"
mkdir -p "$NS_STATE"; chmod 700 "$NS_STATE"
if ! mkdir "$NS_STATE/control.lock" 2>/dev/null; then
    lock_pid=$(cat "$NS_STATE/control.lock/pid" 2>/dev/null || :)
    if ns_uint "$lock_pid" 1 4194304 && ! kill -0 "$lock_pid" 2>/dev/null; then
        rm -f "$NS_STATE/control.lock/pid"; rmdir "$NS_STATE/control.lock"
        mkdir "$NS_STATE/control.lock" || exit 1
    else echo '另一个插件操作正在执行，取消本次安装，请稍后重试。' >&2; exit 1; fi
fi
control_locked=1
printf '%s\n' "$$" > "$NS_STATE/control.lock/pid"

# Record preexisting files and refuse unrelated installations with the same names.
: > "$BASE/old-files"; : > "$BASE/new-files"
while IFS= read -r file; do
    case "$file" in etc/config/network_stability) continue;; esac
    if [ -L "/$file" ]; then echo "目标文件为符号链接，取消安装：/$file" >&2; exit 1; fi
    if [ -e "/$file" ]; then
        [ -f /usr/share/network-stability/version ] || { echo "发现同名文件，取消安装：/$file" >&2; exit 1; }
        printf '%s\n' "$file" >> "$BASE/old-files"
    else
        printf '%s\n' "$file" >> "$BASE/new-files"
    fi
done < "$BASE/files.list"
if [ -L /etc/config/network_stability ]; then echo '配置文件不能是符号链接。' >&2; exit 1; fi
# BusyBox tar rejects an empty archive on a first installation.
if [ -s "$BASE/old-files" ]; then tar -czf "$BASE/backup.tar.gz" -C / -T "$BASE/old-files"; fi

echo '检查并安装运行依赖（缺失依赖时需要联网，内核模块从本机固件源获取）……'
set -- luci-base rpcd-mod-file jshn ip-full tc-full kmod-sched-core kmod-sched-prio kmod-netem kmod-sched-flower kmod-ifb
ns_pm_ensure "$@" || exit 1
# Old workers have their old cleanup functions loaded in memory. Do not run an
# older, marker-only cleanup against queues which may now contain foreign rules.
# Quiesce only positively identified plugin workers, then let the NEW recovery
# code inspect the intact kernel rules after deployment. There is no respawn.
old_workers=$(ns_worker_pids)
if [ -n "$old_workers" ]; then
    echo '停止旧测试进程，稍后由新版恢复逻辑核验并清理规则……'
    for old_pid in $old_workers; do kill -KILL "$old_pid" 2>/dev/null || :; done
    for old_pid in $old_workers; do
        attempts=0
        while ns_alive "$old_pid"; do
            attempts=$((attempts + 1)); [ "$attempts" -lt 10 ] || { echo '旧测试进程未退出，取消安装。' >&2; exit 1; }
            sleep 1
        done
    done
fi
echo '部署中文管理页面……'
installed=1
while IFS= read -r file; do
    case "$file" in etc/config/network_stability) [ ! -f "/$file" ] || continue;; esac
    mkdir -p "/${file%/*}"
    cp -p "$BASE/root/$file" "/$file"
done < "$BASE/files.list"
chmod 600 /etc/config/network_stability
# The new recovery code also handles legacy queues whose /tmp markers were lost.
# Do not report a successful upgrade while verified test rules remain active.
/etc/init.d/network-stability stop || exit 1
/usr/share/network-stability/engine.sh recover || exit 1
. /usr/share/network-stability/common.sh
ns_log 信息 "好爸爸坏爸爸 $version 安装完成；内核 $(uname -r)；测试未自动启动。"
/etc/init.d/network-stability enable
. /usr/share/network-stability/logging.sh
crontab -u root -l > "$BASE/previous-cron" 2>/dev/null || :
ns_log_cron_sync add
cron_changed=1
rm -f /tmp/luci-indexcache
for file in /tmp/luci-modulecache/*; do [ ! -f "$file" ] || rm -f "$file"; done
/etc/init.d/rpcd restart
echo '安装完成。刷新或重新登录路由器后台，打开「服务 → 好爸爸坏爸爸」。'
echo '安装不会自动执行计划；选择设备与时间，先点击「保存设置」，再点击「启用计划」。'
echo '卸载可在插件页面点击「卸载插件」，设置和共享依赖会保留。'
