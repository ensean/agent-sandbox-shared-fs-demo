#!/usr/bin/env bash
# EC2 权限 + 访问密码 + 应用打包上传 + 只放 CloudFront 的 Web 安全组
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default} --region ${REGION:-ap-northeast-1}"
HERE=$(cd "$(dirname "$0")" && pwd)
APP="$HERE/../app"
source "$HERE/state.env"
save(){ echo "$1=$2" >> "$HERE/state.env"; export "$1=$2"; }
R=${REGION:-ap-northeast-1}
CI_ARN="arn:aws:bedrock-agentcore:$R:$ACCT:code-interpreter-custom/$CI_ID"
PARAM=/efs-pty-demo/password
: "${MODEL_ID:?export MODEL_ID=<Bedrock 推理配置 ID，例如 global.<vendor>.<model>>}"
MODEL_BASE=${MODEL_ID#*.}   # 去掉 global./jp./us. 等跨区域前缀，得到基础模型 ID

aws iam put-role-policy $P --role-name efs-pty-demo-ec2 --policy-name demo-app --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
{\"Effect\":\"Allow\",\"Action\":[\"s3files:ClientMount\",\"s3files:ClientWrite\"],\"Resource\":\"$S3F_ARN\"},
{\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:GetObjectVersion\"],\"Resource\":\"arn:aws:s3:::$S3F_BUCKET/*\"},
{\"Effect\":\"Allow\",\"Action\":\"s3:ListBucket\",\"Resource\":\"arn:aws:s3:::$S3F_BUCKET\"},
{\"Effect\":\"Allow\",\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$BUCKET/app/*\"},
{\"Effect\":\"Allow\",\"Action\":[\"bedrock-agentcore:StartCodeInterpreterSession\",\"bedrock-agentcore:InvokeCodeInterpreter\",\"bedrock-agentcore:StopCodeInterpreterSession\",\"bedrock-agentcore:GetCodeInterpreterSession\"],\"Resource\":\"$CI_ARN\"},
{\"Effect\":\"Allow\",\"Action\":[\"bedrock:InvokeModel\",\"bedrock:InvokeModelWithResponseStream\"],\"Resource\":[\"arn:aws:bedrock:$R:$ACCT:inference-profile/$MODEL_ID\",\"arn:aws:bedrock:*::foundation-model/$MODEL_BASE*\",\"arn:aws:bedrock:::foundation-model/$MODEL_BASE*\"]},
{\"Effect\":\"Allow\",\"Action\":\"ssm:GetParameter\",\"Resource\":\"arn:aws:ssm:$R:$ACCT:parameter$PARAM\"}
]}"

if ! aws ssm get-parameter $P --name $PARAM >/dev/null 2>&1; then
  PW=$(python3 -c "import secrets;print(secrets.token_urlsafe(12))")
  aws ssm put-parameter $P --name $PARAM --type SecureString --value "$PW" >/dev/null
fi
save PASSWORD_PARAM $PARAM
save MODEL_ID "$MODEL_ID"

cat > "$APP/config.json" <<EOF
{"region":"$R","ci_id":"$CI_ID","efs_ap_arn":"$AP_ARN","efs_fs_arn":"$FS_ARN",
 "s3f_ap_arn":"$S3F_AP_ARN","s3f_fs_arn":"$S3F_ARN","s3f_bucket":"$S3F_BUCKET","s3f_prefix":"demo/",
 "password_param":"$PARAM","model_id":"$MODEL_ID"}
EOF
for f in server.py index.html config.json; do aws s3 cp $P --quiet "$APP/$f" "s3://$BUCKET/app/$f"; done

if [ -z "${SG_WEB:-}" ]; then
  SG_WEB=$(aws ec2 create-security-group $P --group-name efs-pty-demo-web --description "demo web 8080 from CloudFront only" --vpc-id $VPC --query GroupId --output text)
  save SG_WEB $SG_WEB
  PL=$(aws ec2 describe-managed-prefix-lists $P --filters Name=prefix-list-name,Values=com.amazonaws.global.cloudfront.origin-facing --query 'PrefixLists[0].PrefixListId' --output text)
  aws ec2 authorize-security-group-ingress $P --group-id $SG_WEB --ip-permissions "IpProtocol=tcp,FromPort=8080,ToPort=8080,PrefixListIds=[{PrefixListId=$PL,Description=CloudFront}]" >/dev/null
  aws ec2 modify-instance-attribute $P --instance-id $EC2_ID --groups $SG_CLIENT $SG_WEB
fi
sort -u -t= -k1,1 "$HERE/state.env" -o "$HERE/state.env"
echo "SG_WEB=$SG_WEB"
