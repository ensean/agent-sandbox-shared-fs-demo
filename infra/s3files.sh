#!/usr/bin/env bash
# 建 S3 Files：版本化 bucket + 桶访问角色 + 文件系统 + 挂载点 + Access Point(/demo -> 前缀 demo/)
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default} --region ${REGION:-ap-northeast-1}"
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/state.env"
save(){ echo "$1=$2" >> "$HERE/state.env"; export "$1=$2"; }
R=${REGION:-ap-northeast-1}

S3F_BUCKET=efs-pty-demo-s3files-$ACCT-apn1
if ! aws s3api head-bucket $P --bucket $S3F_BUCKET 2>/dev/null; then
  aws s3api create-bucket $P --bucket $S3F_BUCKET --create-bucket-configuration LocationConstraint=$R >/dev/null
  aws s3api put-public-access-block $P --bucket $S3F_BUCKET --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-versioning $P --bucket $S3F_BUCKET --versioning-configuration Status=Enabled
fi
save S3F_BUCKET $S3F_BUCKET

SYNC_ROLE=efs-pty-demo-s3files-sync
if ! aws iam get-role $P --role-name $SYNC_ROLE >/dev/null 2>&1; then
  aws iam create-role $P --role-name $SYNC_ROLE --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"elasticfilesystem.amazonaws.com\"},\"Action\":\"sts:AssumeRole\",\"Condition\":{\"StringEquals\":{\"aws:SourceAccount\":\"$ACCT\"},\"ArnLike\":{\"aws:SourceArn\":\"arn:aws:s3files:$R:$ACCT:file-system/*\"}}}]}" >/dev/null
fi
aws iam put-role-policy $P --role-name $SYNC_ROLE --policy-name sync --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[
{\"Effect\":\"Allow\",\"Action\":[\"s3:ListBucket\",\"s3:ListBucketVersions\"],\"Resource\":\"arn:aws:s3:::$S3F_BUCKET\",\"Condition\":{\"StringEquals\":{\"aws:ResourceAccount\":\"$ACCT\"}}},
{\"Effect\":\"Allow\",\"Action\":[\"s3:AbortMultipartUpload\",\"s3:DeleteObject*\",\"s3:GetObject*\",\"s3:List*\",\"s3:PutObject*\"],\"Resource\":\"arn:aws:s3:::$S3F_BUCKET/*\",\"Condition\":{\"StringEquals\":{\"aws:ResourceAccount\":\"$ACCT\"}}},
{\"Effect\":\"Allow\",\"Action\":[\"kms:GenerateDataKey\",\"kms:Encrypt\",\"kms:Decrypt\",\"kms:ReEncryptFrom\",\"kms:ReEncryptTo\"],\"Condition\":{\"StringLike\":{\"kms:ViaService\":\"s3.$R.amazonaws.com\",\"kms:EncryptionContext:aws:s3:arn\":[\"arn:aws:s3:::$S3F_BUCKET\",\"arn:aws:s3:::$S3F_BUCKET/*\"]}},\"Resource\":\"arn:aws:kms:$R:$ACCT:*\"},
{\"Effect\":\"Allow\",\"Action\":[\"events:DeleteRule\",\"events:DisableRule\",\"events:EnableRule\",\"events:PutRule\",\"events:PutTargets\",\"events:RemoveTargets\"],\"Condition\":{\"StringEquals\":{\"events:ManagedBy\":\"elasticfilesystem.amazonaws.com\"}},\"Resource\":[\"arn:aws:events:*:*:rule/DO-NOT-DELETE-S3-Files*\"]},
{\"Effect\":\"Allow\",\"Action\":[\"events:DescribeRule\",\"events:ListRuleNamesByTarget\",\"events:ListRules\",\"events:ListTargetsByRule\"],\"Resource\":[\"arn:aws:events:*:*:rule/*\"]}
]}"
sleep 10

if [ -z "${S3F_ID:-}" ]; then
  S3F_ID=$(aws s3files create-file-system $P --bucket arn:aws:s3:::$S3F_BUCKET --role-arn arn:aws:iam::$ACCT:role/$SYNC_ROLE \
    --tags key=Name,value=efs-pty-demo --query fileSystemId --output text)
  save S3F_ID $S3F_ID
fi
for i in $(seq 1 40); do
  st=$(aws s3files get-file-system $P --file-system-id $S3F_ID --query status --output text)
  [ "$st" = available ] && break; sleep 5
done
echo "fs status=$st"
if [ -z "${S3F_MT:-}" ]; then
  S3F_MT=$(aws s3files create-mount-target $P --file-system-id $S3F_ID --subnet-id $SUBNET_A --security-groups $SG_EFS --query mountTargetId --output text)
  save S3F_MT $S3F_MT
  aws s3files create-mount-target $P --file-system-id $S3F_ID --subnet-id $SUBNET_C --security-groups $SG_EFS >/dev/null
fi
if [ -z "${S3F_AP_ID:-}" ]; then
  S3F_AP_ARN=$(aws s3files create-access-point $P --file-system-id $S3F_ID \
    --posix-user uid=1000,gid=1000 \
    --root-directory 'path=/demo,creationPermissions={ownerUid=1000,ownerGid=1000,permissions=0775}' \
    --query accessPointArn --output text)
  save S3F_AP_ARN $S3F_AP_ARN
  save S3F_AP_ID ${S3F_AP_ARN##*/}
fi
save S3F_ARN "arn:aws:s3files:$R:$ACCT:file-system/$S3F_ID"

# 沙箱执行角色加 S3 Files 挂载权限
aws iam put-role-policy $P --role-name efs-pty-demo-exec --policy-name s3files-mount --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3files:ClientMount\",\"s3files:ClientWrite\"],\"Resource\":\"arn:aws:s3files:$R:$ACCT:file-system/$S3F_ID\"}]}"
sort -u -t= -k1,1 "$HERE/state.env" -o "$HERE/state.env"
grep S3F "$HERE/state.env"
