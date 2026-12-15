#!/usr/bin/env bash
# 在测试账号建 EFS + AP + SG + 角色（幂等性有限，重复执行前先看 state.env）
set -euo pipefail
export AWS_PROFILE=${AWS_PROFILE_NAME:-default} AWS_REGION=${REGION:-ap-northeast-1}
HERE=$(cd "$(dirname "$0")" && pwd)
STATE="$HERE/state.env"
touch "$STATE"; source "$STATE"
save(){ echo "$1=$2" >> "$STATE"; export "$1=$2"; }

# 需要事先指定：一个 VPC、两个不同可用区的子网。SUBNET_A 必须是私有子网（经 NAT 出网），EC2 和 CloudFront VPC origin 放这里
: "${VPC:?export VPC=vpc-xxx}" "${SUBNET_A:?export SUBNET_A=subnet-xxx（私有子网）}" "${SUBNET_C:?export SUBNET_C=subnet-yyy（另一个可用区）}"
ACCT=$(aws sts get-caller-identity --query Account --output text)
save REGION "$AWS_REGION"; save ACCT "$ACCT"; save VPC "$VPC"; save SUBNET_A "$SUBNET_A"; save SUBNET_C "$SUBNET_C"

if [ -z "${SG_CLIENT:-}" ]; then
  SG_CLIENT=$(aws ec2 create-security-group --group-name efs-pty-demo-client --description "runtime+sandbox clients" --vpc-id $VPC --query GroupId --output text)
  save SG_CLIENT "$SG_CLIENT"
fi
if [ -z "${SG_EFS:-}" ]; then
  SG_EFS=$(aws ec2 create-security-group --group-name efs-pty-demo-efs --description "efs mount targets" --vpc-id $VPC --query GroupId --output text)
  save SG_EFS "$SG_EFS"
  aws ec2 authorize-security-group-ingress --group-id $SG_EFS --ip-permissions "IpProtocol=tcp,FromPort=2049,ToPort=2049,UserIdGroupPairs=[{GroupId=$SG_CLIENT}]" >/dev/null
fi

if [ -z "${FS_ID:-}" ]; then
  FS_ID=$(aws efs create-file-system --encrypted --throughput-mode elastic --performance-mode generalPurpose \
    --tags Key=Name,Value=efs-pty-demo --query FileSystemId --output text)
  save FS_ID "$FS_ID"
  until [ "$(aws efs describe-file-systems --file-system-id $FS_ID --query 'FileSystems[0].LifeCycleState' --output text)" = available ]; do sleep 3; done
  for s in $SUBNET_A $SUBNET_C; do
    aws efs create-mount-target --file-system-id $FS_ID --subnet-id $s --security-groups $SG_EFS >/dev/null
  done
fi
if [ -z "${AP_ID:-}" ]; then
  AP_ID=$(aws efs create-access-point --file-system-id $FS_ID \
    --posix-user Uid=1000,Gid=1000 \
    --root-directory 'Path=/demo,CreationInfo={OwnerUid=1000,OwnerGid=1000,Permissions=0775}' \
    --tags Key=Name,Value=efs-pty-demo --query AccessPointId --output text)
  save AP_ID "$AP_ID"
fi
save FS_ARN "arn:aws:elasticfilesystem:$AWS_REGION:$ACCT:file-system/$FS_ID"
save AP_ARN "arn:aws:elasticfilesystem:$AWS_REGION:$ACCT:access-point/$AP_ID"

# 执行角色：Runtime 和沙箱共用一个（演示用；生产建议分开）
ROLE=efs-pty-demo-exec
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"bedrock-agentcore.amazonaws.com\"},\"Action\":\"sts:AssumeRole\",\"Condition\":{\"StringEquals\":{\"aws:SourceAccount\":\"$ACCT\"}}}]}" >/dev/null
fi
aws iam put-role-policy --role-name $ROLE --policy-name efs-mount --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
 {\"Effect\":\"Allow\",\"Action\":[\"elasticfilesystem:ClientMount\",\"elasticfilesystem:ClientWrite\"],\"Resource\":\"$FS_ARN\",\"Condition\":{\"StringEquals\":{\"elasticfilesystem:AccessPointArn\":\"$AP_ARN\"}}},
 {\"Effect\":\"Allow\",\"Action\":[\"elasticfilesystem:DescribeAccessPoints\",\"elasticfilesystem:DescribeMountTargets\",\"elasticfilesystem:DescribeFileSystems\"],\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"logs:CreateLogGroup\",\"logs:CreateLogStream\",\"logs:PutLogEvents\",\"logs:DescribeLogStreams\"],\"Resource\":\"arn:aws:logs:$AWS_REGION:$ACCT:log-group:/aws/bedrock-agentcore/*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\"],\"Resource\":\"arn:aws:s3:::efs-pty-demo-$ACCT-apn1/*\"}
]}"
save ROLE_ARN "arn:aws:iam::$ACCT:role/$ROLE"

BUCKET=efs-pty-demo-$ACCT-apn1
if ! aws s3api head-bucket --bucket $BUCKET 2>/dev/null; then
  aws s3api create-bucket --bucket $BUCKET --create-bucket-configuration LocationConstraint=$AWS_REGION >/dev/null
  aws s3api put-public-access-block --bucket $BUCKET --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
fi
save BUCKET "$BUCKET"
sort -u -t= -k1,1 "$STATE" -o "$STATE"
cat "$STATE"
