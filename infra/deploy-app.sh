#!/usr/bin/env bash
# 把 app/ 下的代码上传到 S3，并通过 SSM Run Command 让 EC2 拉取后重启服务
#   bash deploy-app.sh            # 只更新应用
#   bash deploy-app.sh provision  # 首次：在 EC2 上挂 S3 Files、建 demo 用户、装依赖、起服务
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default}"
HERE=$(cd "$(dirname "$0")" && pwd)
APP="$HERE/../app"
source "$HERE/state.env"
R="--region $REGION"

for f in server.py agent.py index.html agent.html shell.html config.json; do
  aws s3 cp $P $R --quiet "$APP/$f" "s3://$BUCKET/app/$f"
done
for f in provision-ec2.sh ttyd-theme.sh; do aws s3 cp $P $R --quiet "$HERE/$f" "s3://$BUCKET/app/$f"; done

S3F_MT_IP=$(aws s3files list-mount-targets $P $R --file-system-id $S3F_ID --output json | python3 -c \
  "import sys,json;print([m.get('ipv4Address') or m.get('ipAddress') for m in json.load(sys.stdin)['mountTargets'] if m['subnetId']=='$SUBNET_A'][0])")

if [ "${1:-}" = provision ]; then
  CMDS=("aws s3 cp --quiet $R s3://$BUCKET/app/provision-ec2.sh /root/provision-ec2.sh"
        "bash /root/provision-ec2.sh $BUCKET $S3F_ID $S3F_AP_ID $S3F_MT_IP 2>&1 | tail -30")
else
  CMDS=("for f in server.py agent.py index.html agent.html shell.html config.json; do aws s3 cp --quiet $R s3://$BUCKET/app/\$f /opt/demoapp/\$f; done"
        "chown -R demoapp /opt/demoapp")
fi
CMDS+=("aws s3 cp --quiet $R s3://$BUCKET/app/ttyd-theme.sh /root/ttyd-theme.sh && bash /root/ttyd-theme.sh"
       "systemctl restart demoapp" "sleep 3" "systemctl is-active demoapp ttyd" "curl -s http://127.0.0.1:8080/healthz")

PARAMS=$(mktemp)
python3 - "$PARAMS" "${CMDS[@]}" <<'EOF'
import json, sys
json.dump({"commands": sys.argv[2:], "executionTimeout": ["900"]}, open(sys.argv[1], "w"))
EOF
CID=$(aws ssm send-command $P $R --instance-ids $EC2_ID --document-name AWS-RunShellScript --parameters "file://$PARAMS" --query Command.CommandId --output text)
rm -f "$PARAMS"
for i in $(seq 1 60); do
  ST=$(aws ssm get-command-invocation $P $R --command-id $CID --instance-id $EC2_ID --query Status --output text 2>/dev/null || echo Pending)
  case $ST in Success|Failed|Cancelled|TimedOut) break;; esac; sleep 5
done
aws ssm get-command-invocation $P $R --command-id $CID --instance-id $EC2_ID --query '[Status,StandardOutputContent]' --output text | tail -8
