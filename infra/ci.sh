#!/usr/bin/env bash
# 建 VPC 模式的 Code Interpreter（挂载在启动会话时传入，所以这里不带 filesystem 配置）
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default} --region ${REGION:-ap-northeast-1}"
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/state.env"
if [ -z "${CI_ID:-}" ]; then
  CI_ID=$(aws bedrock-agentcore-control create-code-interpreter $P --name efs_pty_demo --execution-role-arn "$ROLE_ARN" \
    --network-configuration "networkMode=VPC,vpcConfig={securityGroups=[$SG_CLIENT],subnets=[$SUBNET_A,$SUBNET_C]}" \
    --query codeInterpreterId --output text)
  echo "CI_ID=$CI_ID" >> "$HERE/state.env"
fi
for i in $(seq 1 40); do
  ST=$(aws bedrock-agentcore-control get-code-interpreter $P --code-interpreter-id "$CI_ID" --query status --output text)
  [ "$ST" = READY ] && break; sleep 10
done
echo "CI_ID=$CI_ID status=$ST"
