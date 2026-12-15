#!/usr/bin/env bash
# 部署 Go 版后端：编译 → 上传 S3 → 经 SSM 让 EC2 拉取并把 demoapp 服务切到 Go 二进制。
#   bash deploy-go.sh          # 切到 Go 版
#   bash deploy-go.sh python   # 切回 Python 版（Python 代码仍在 /opt/demoapp）
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default}"
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/state.env"
R="--region $REGION"

if [ "${1:-}" = python ]; then
  EXEC="/usr/bin/python3.12 /opt/demoapp/server.py"
  CMDS=()
else
  bash "$HERE/../app-go/build.sh" >/dev/null
  aws s3 cp $P $R --quiet "$HERE/../app-go/bin/demoapp-linux-arm64" "s3://$BUCKET/app/demoapp-go"
  aws s3 cp $P $R --quiet "$HERE/../app/config.json" "s3://$BUCKET/app/config.json"
  EXEC="/opt/demoapp/demoapp-go -config /opt/demoapp/config.json"
  CMDS=("aws s3 cp --quiet $R s3://$BUCKET/app/demoapp-go /opt/demoapp/demoapp-go.new"
        "aws s3 cp --quiet $R s3://$BUCKET/app/config.json /opt/demoapp/config.json"
        "chmod 755 /opt/demoapp/demoapp-go.new && mv -f /opt/demoapp/demoapp-go.new /opt/demoapp/demoapp-go"
        "chown -R demoapp /opt/demoapp")
fi
CMDS+=("sed -i 's#^ExecStart=.*#ExecStart=$EXEC#' /etc/systemd/system/demoapp.service"
       "systemctl daemon-reload" "systemctl reset-failed demoapp || true" "systemctl restart demoapp" "sleep 3"
       "systemctl is-active demoapp" "grep ^ExecStart /etc/systemd/system/demoapp.service"
       "curl -s http://127.0.0.1:8080/healthz" "journalctl -u demoapp --no-pager -n 3 | tail -3")

PARAMS=$(mktemp)
python3 - "$PARAMS" "${CMDS[@]}" <<'EOF'
import json, sys
json.dump({"commands": sys.argv[2:], "executionTimeout": ["600"]}, open(sys.argv[1], "w"))
EOF
CID=$(aws ssm send-command $P $R --instance-ids $EC2_ID --document-name AWS-RunShellScript --parameters "file://$PARAMS" --query Command.CommandId --output text)
rm -f "$PARAMS"
for i in $(seq 1 60); do
  ST=$(aws ssm get-command-invocation $P $R --command-id $CID --instance-id $EC2_ID --query Status --output text 2>/dev/null || echo Pending)
  case $ST in Success|Failed|Cancelled|TimedOut) break;; esac; sleep 3
done
aws ssm get-command-invocation $P $R --command-id $CID --instance-id $EC2_ID --query '[Status,StandardOutputContent,StandardErrorContent]' --output text | tail -8
