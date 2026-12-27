#!/bin/bash
# 新聞更新腳本：抓取 → 選篇 → 摘要 → 建頁 → 推送
# 注意：用 workspace venv 嘅 python3（有 feedparser/bs4/requests/opencc）。唔好用裸 python3 ——
# Hermes gateway 嘅 PATH 會先解到 Hermes 自己的 venv，嗰個冇 feedparser，會 ModuleNotFoundError。
#
# GitHub 憑證唔放 workspace（re-clone 會蒸發）：
#   ~/.hermes/profiles/chrissy/secrets/github_sicsicduck_deploy_key（chmod 600）
#   ~/.hermes/profiles/chrissy/.env: SICSICDUCK_GIT_SSH_KEY=<上面路徑>
#   pub key 加落 GitHub repo Settings → Deploy keys（write access）。
#   冇 deploy key 時自動 fallback 用 HTTPS origin（靠 ~/.git-credentials）。
export PATH="/home/freet/.nvm/versions/node/v24.18.0/bin:/usr/bin:/bin:$PATH"
PY=/home/freet/.openclaw/workspace/sicsicduck/venv/bin/python3
PROFILE_DIR=/home/freet/.hermes/profiles/chrissy
cd /home/freet/.openclaw/workspace/sicsicduck || exit 1
[ -f "$PROFILE_DIR/.env" ] && export $(grep -v '^#' "$PROFILE_DIR/.env" | xargs) 2>/dev/null
[ -f .env ] && export $(grep -v '^#' .env | xargs) 2>/dev/null

# 日誌放 profile logs（/tmp 會被清）
LOG_DIR="$PROFILE_DIR/logs"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/sicsicduck-news.log"
ln -sf "$LOG" /tmp/sicsicduck-news.log 2>/dev/null
echo "===== $(date '+%F %T') cron_news start =====" >> "$LOG"

PUSH_TIMEOUT=60
PUSH_RETRIES=3
PUSH_URL=""
if [ -n "$SICSICDUCK_GIT_SSH_KEY" ] && [ -f "$SICSICDUCK_GIT_SSH_KEY" ]; then
  chmod 600 "$SICSICDUCK_GIT_SSH_KEY" 2>/dev/null
  export GIT_SSH_COMMAND="ssh -i $SICSICDUCK_GIT_SSH_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
  PUSH_URL="git@github.com:freetadi-cell/sicsicduck.git"
fi

# 通知頻率控制
NOTIFY_HOURS=(8 12 17 22)
NOTIFY_NOW=$(date '+%H')
NOTIFY_YES=0
for h in "${NOTIFY_HOURS[@]}"; do
  if [ "$NOTIFY_NOW" -eq "$h" ]; then NOTIFY_YES=1; break; fi
done
export SIC_NEWS_NOTIFY="$NOTIFY_YES"

# 1) 抓取新聞
if ! $PY scripts/fetch_news.py >> "$LOG" 2>&1; then
  echo "❌ 新聞抓取失敗，請檢查 $LOG"
  exit 1
fi

# 2) 揀選 top 3
if ! $PY scripts/select_top.py --top 3 --max-per-source 1 >> "$LOG" 2>&1; then
  echo "[cron_news] select_top 失敗" >> "$LOG"
fi

# 2.5) 清理 14 日以上舊新聞（news.json + articles_cache）
find articles_cache -name '*.json' -mtime +14 -delete 2>/dev/null
$PY - <<'PY'
import json
from datetime import datetime, timedelta
from pathlib import Path
root = Path('/home/freet/.openclaw/workspace/sicsicduck')
p = root / 'data' / 'news.json'
nj = json.loads(p.read_text(encoding='utf-8'))
cut = (datetime.now() - timedelta(days=14)).timestamp()
arts = nj.get('articles', [])
before = len(arts)
nj['articles'] = [a for a in arts if not (a.get('pubDate') or '')[:19] or (lambda ts: ts >= cut)(
    datetime.strptime(a['pubDate'][:19], '%Y-%m-%d %H:%M:%S').timestamp())]
if len(nj['articles']) != before:
    p.write_text(json.dumps(nj, ensure_ascii=False), encoding='utf-8')
    print(f"[cron_news] 清理 {before - len(nj['articles'])} 篇 >14日舊文")
PY

# 3) 摘要
if ! $PY scripts/fetch_article_body.py --all-sources 10 >> "$LOG" 2>&1; then
  echo "[cron_news] 摘要生成失敗（已跳過）" >> "$LOG"
fi

# 4) 重建 news.html
./venv/bin/python3 scripts/build_news_local.py --summary-only >> "$LOG" 2>&1

# 5) 提交變更
git add -A
if git diff --staged --quiet; then
  if [ "$SIC_NEWS_NOTIFY" -eq 1 ]; then
    echo "✅ 新聞更新：無新變更"
  fi
  exit 0
fi
git commit -m "Auto: news update $(date '+%Y-%m-%d %H:%M')" >> "$LOG" 2>&1

# 6) 推送（認證錯誤即刻 fail fast，唔好當網絡問題重試）
push_ok=0
push_err=""
for i in $(seq 1 $PUSH_RETRIES); do
  out=$(timeout $PUSH_TIMEOUT git push ${PUSH_URL:-origin} master 2>&1)
  rc=$?
  echo "$out" >> "$LOG"
  if [ $rc -eq 0 ]; then
    push_ok=1; break
  fi
  if echo "$out" | grep -qE 'could not read Username|Authentication failed|Permission denied \(publickey\)|Support for password authentication was removed|Invalid username or token|Repository not found'; then
    push_err=$(echo "$out" | grep -m1 -E 'could not read Username|Authentication failed|Permission denied \(publickey\)|Support for password authentication was removed|Invalid username or token|Repository not found' | tr -d '\r')
    echo "[cron_news] 推送認證失敗（唔重試）：$push_err" >> "$LOG"
    break
  fi
  echo "[cron_news] push 第 ${i} 次失敗，重試中..." >> "$LOG"
  sleep 5
done

# 7) 通知
if [ "$push_ok" -eq 1 ]; then
  if [ "$SIC_NEWS_NOTIFY" -eq 1 ]; then
    echo "📰 新聞更新完成 ✅"
  fi
else
  if [ -n "$push_err" ]; then
    echo "❌ 新聞推送失敗：GitHub 認證錯誤（$push_err）。請檢查 deploy key / 憑證，詳見 $LOG"
  else
    echo "❌ 新聞推送失敗（重試 ${PUSH_RETRIES} 次），請檢查 $LOG"
  fi
  exit 1
fi
