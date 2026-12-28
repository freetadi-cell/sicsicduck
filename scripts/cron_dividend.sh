#!/bin/bash
# 股息率更新：跑 update_dividend_stocks.py，更新 data/dividend_stocks.json
# dividend-stocks.html 前端會自動 fetch 個 JSON，所以更新 JSON 就等於更新頁面。
# 注意：playwright + yfinance 裝喺 workspace venv（venv/bin/python3），唔係系統 python3。
cd /home/freet/.openclaw/workspace/sicsicduck || exit 1

# 單機鎖：唔好兩個 run 同時寫同一份 dividend_stocks.json 同爭 git。
# (16:56 / 16:59 就係咁撞過一次 — 手動 run 同 cron run 重疊)
LOCK=data/.dividend_stocks_update.lock
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "⏳ 股息率更新：另一個 run 仲進行中，今次跳過"
  exit 0
fi

PY=./venv/bin/python3
LOG=data/dividend_stocks_update.log
$PY scripts/update_dividend_stocks.py >> "$LOG" 2>&1
RC=$?

if [ $RC -ne 0 ]; then
  echo "❌ 股息率更新失敗（exit $RC），請檢查 data/dividend_stocks_update.log"
  exit 1
fi

# 更新咗 JSON → commit + push（頁面靠 JSON）
git add data/dividend_stocks.json
if git diff --staged --quiet; then
  echo "✅ 股息率更新：無變更"
  exit 0
fi
git commit -m "Auto: dividend stocks update $(date '+%Y-%m-%d %H:%M')" >> "$LOG" 2>&1

push_ok=0
for i in 1 2 3; do
  if timeout 60 git push origin master >> "$LOG" 2>&1; then push_ok=1; break; fi
  sleep 5
done

if [ $push_ok -eq 1 ]; then
  n=$(/usr/bin/python3 -c "import json;print(len(json.load(open('data/dividend_stocks.json')).get('stocks',[])))" 2>/dev/null)
  echo "📈 股息率更新完成 ✅（${n:-?} 隻股）"
else
  echo "❌ 股息率推送失敗，請檢查 $LOG"
  exit 1
fi
