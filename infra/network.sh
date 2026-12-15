#!/usr/bin/env bash
# 空账号补网络：在默认 VPC 里建一个经 NAT 出网的私有子网（Agent EC2 / CloudFront VPC origin 用）
# 用法：VPC=vpc-xxx PUB_SUBNET=subnet-公有(同AZ) AZ_ID=apne1-az4 CIDR=172.31.200.0/24 bash network.sh
set -euo pipefail
P="--profile ${AWS_PROFILE_NAME:-default} --region ${REGION:-ap-northeast-1}"
: "${VPC:?}" "${PUB_SUBNET:?}" "${AZ_ID:?}" "${CIDR:=172.31.200.0/24}"
TAG='ResourceType=%s,Tags=[{Key=Name,Value=efs-pty-demo},{Key=Project,Value=efs-pty-demo}]'

SUB=$(aws ec2 create-subnet $P --vpc-id $VPC --availability-zone-id $AZ_ID --cidr-block $CIDR \
  --tag-specifications "$(printf "$TAG" subnet)" --query Subnet.SubnetId --output text)
ALLOC=$(aws ec2 allocate-address $P --domain vpc --tag-specifications "$(printf "$TAG" elastic-ip)" --query AllocationId --output text)
NAT=$(aws ec2 create-nat-gateway $P --subnet-id $PUB_SUBNET --allocation-id $ALLOC \
  --tag-specifications "$(printf "$TAG" natgateway)" --query NatGateway.NatGatewayId --output text)
aws ec2 wait nat-gateway-available $P --nat-gateway-ids $NAT
RT=$(aws ec2 create-route-table $P --vpc-id $VPC --tag-specifications "$(printf "$TAG" route-table)" --query RouteTable.RouteTableId --output text)
aws ec2 create-route $P --route-table-id $RT --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT >/dev/null
aws ec2 associate-route-table $P --route-table-id $RT --subnet-id $SUB >/dev/null
echo "PRIVATE_SUBNET=$SUB NAT=$NAT EIP_ALLOC=$ALLOC RT=$RT"
