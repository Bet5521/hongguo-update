#!/usr/bin/env bash
# shortdramacat-memguard.sh — ShortDramaCat 内存守护
# 场景: 32 位 armhf 主机用 qemu-aarch64-static 跑 AArch64 版 ShortDramaCat，
#       播放时应用堆内存单调增长且不归还 (~12MB/min)，1GB 设备约 60 分钟 OOM。
# 策略: 定时检查 RSS；空闲(无播放连接)且超软阈值 -> 无感重启回收；
#       达到硬阈值 -> 强制重启保命。重启后做健康检查并打印实际释放量。
# 用法: shortdramacat-memguard.sh [-f] [-h]
#   -f  强制回收（忽略阈值，供低峰手动调用）
set -Eeuo pipefail

SERVICE=shortdramacat.service
PORT=${SDC_PORT:-9587}
SOFT_KB=${SDC_SOFT_KB:-358400}   # 350MB 空闲时回收
HARD_KB=${SDC_HARD_KB:-573440}   # 560MB 强制保命
PING_TRY=${SDC_PING_TRY:-20}
LOCK=/run/shortdramacat-memguard.lock
FORCE=0

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

while getopts ':fh' o; do
  case $o in
    f) FORCE=1 ;;
    h) sed -n '2,8p' "$0"; exit 0 ;;
    *) die '未知参数，用 -h 查看用法' ;;
  esac
done

exec 9>"$LOCK"
flock -n 9 || { log '已有实例运行，跳过'; exit 0; }

[ "$(id -u)" -eq 0 ] || die '需要 root'
command -v systemctl >/dev/null || die '缺少 systemctl'
command -v curl >/dev/null || die '缺少 curl'
systemctl is-active --quiet "$SERVICE" || { log '服务未运行，跳过'; exit 0; }

PID=$(systemctl show -p ExecMainPID --value "$SERVICE")
[ -r "/proc/$PID/status" ] || die "无法读取 PID $PID"
RSS=$(awk '/^VmRSS:/{print $2}' "/proc/$PID/status")
[[ "$RSS" =~ ^[0-9]+$ ]] || die 'RSS 读取异常'
CONNS=$(ss -tn state established "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l)

if [ "$FORCE" -eq 1 ]; then
  REASON='手动/定时强制回收'
elif [ "$RSS" -lt "$SOFT_KB" ]; then
  log "OK rss=${RSS}kB conns=$CONNS (soft=${SOFT_KB}kB hard=${HARD_KB}kB)"
  exit 0
elif [ "$RSS" -ge "$HARD_KB" ]; then
  REASON="触及硬阈值 ${HARD_KB}kB"
elif [ "$CONNS" -eq 0 ]; then
  REASON='超过软阈值且无活跃播放连接'
else
  log "DEFER rss=${RSS}kB conns=$CONNS 未达硬阈值，推迟回收以保护播放"
  exit 0
fi

log "重启服务回收内存: rss=${RSS}kB conns=$CONNS 原因=$REASON"
systemctl restart "$SERVICE" || die '重启失败'

OK=0
for _ in $(seq 1 "$PING_TRY"); do
  if [ "$(curl -fsS -m 2 "http://127.0.0.1:$PORT/api/ping" 2>/dev/null || true)" = 'ok' ]; then OK=1; break; fi
  sleep 1
done
NEW=$(systemctl show -p ExecMainPID --value "$SERVICE")
NEWRSS=$(awk '/^VmRSS:/{print $2}' "/proc/$NEW/status" 2>/dev/null || echo 0)
if [ "$OK" -eq 1 ]; then
  log "回收完成: 释放约 $(( (RSS - NEWRSS) / 1024 ))MB，新 pid=$NEW rss=${NEWRSS}kB，服务健康"
else
  log 'WARN: 重启后健康检查未通过，排查 journalctl -u shortdramacat -n 50'
  exit 1
fi
