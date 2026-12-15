#!/usr/bin/env bash
# 建 CloudFront VPC origin（指向 Agent EC2:8080）和分发；不缓存，转发全部 header/cookie/query，支持 WebSocket
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default}"
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/state.env"
save(){ echo "$1=$2" >> "$HERE/state.env"; export "$1=$2"; }

if [ -z "${VPC_ORIGIN_ID:-}" ]; then
  VPC_ORIGIN_ID=$(aws cloudfront create-vpc-origin $P --vpc-origin-endpoint-config \
    "{\"Name\":\"efs-pty-demo\",\"Arn\":\"arn:aws:ec2:$REGION:$ACCT:instance/$EC2_ID\",\"HTTPPort\":8080,\"HTTPSPort\":443,\"OriginProtocolPolicy\":\"http-only\"}" \
    --query VpcOrigin.Id --output text)
  save VPC_ORIGIN_ID "$VPC_ORIGIN_ID"
fi
until [ "$(aws cloudfront get-vpc-origin $P --id $VPC_ORIGIN_ID --query VpcOrigin.Status --output text)" = Deployed ]; do sleep 20; done

if [ -z "${CF_DIST_ID:-}" ]; then
  DNS=$(aws ec2 describe-instances $P --region $REGION --instance-ids $EC2_ID --query 'Reservations[0].Instances[0].PrivateDnsName' --output text)
  CFG=$(mktemp)
  cat > "$CFG" <<EOF
{
  "CallerReference": "efs-pty-demo-$(date +%s)",
  "Comment": "EFS / S3 Files dual-mount demo (VPC origin -> agent EC2:8080)",
  "Enabled": true, "PriceClass": "PriceClass_200", "HttpVersion": "http2and3",
  "Origins": {"Quantity": 1, "Items": [{
    "Id": "agent-ec2", "DomainName": "$DNS",
    "VpcOriginConfig": {"VpcOriginId": "$VPC_ORIGIN_ID", "OriginReadTimeout": 60, "OriginKeepaliveTimeout": 5},
    "CustomHeaders": {"Quantity": 0}}]},
  "DefaultCacheBehavior": {
    "TargetOriginId": "agent-ec2", "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": {"Quantity": 7, "Items": ["GET","HEAD","OPTIONS","PUT","POST","PATCH","DELETE"],
                       "CachedMethods": {"Quantity": 2, "Items": ["GET","HEAD"]}},
    "CachePolicyId": "4135ea2d-6df8-44a3-9df3-4b5a84be39ad",
    "OriginRequestPolicyId": "216adef6-5c7f-47e4-b989-5492eafa07d3",
    "Compress": true}
}
EOF
  read -r CF_DIST_ID CF_DOMAIN < <(aws cloudfront create-distribution $P --distribution-config "file://$CFG" --query 'Distribution.[Id,DomainName]' --output text)
  rm -f "$CFG"
  save CF_DIST_ID "$CF_DIST_ID"; save CF_DOMAIN "$CF_DOMAIN"
fi
sort -u -t= -k1,1 "$HERE/state.env" -o "$HERE/state.env"
echo "https://$CF_DOMAIN （CachingDisabled + AllViewer；部署约 5~10 分钟）"
