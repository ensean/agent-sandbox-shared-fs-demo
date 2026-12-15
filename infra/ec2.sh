#!/usr/bin/env bash
# 建 Agent 侧 EC2：挂同一个 EFS Access Point，ttyd 只监听 127.0.0.1，通过 SSM 端口转发访问
set -euo pipefail
export AWS_PROFILE=${AWS_PROFILE_NAME:-default} AWS_REGION=${REGION:-ap-northeast-1}
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/state.env"
save(){ echo "$1=$2" >> "$HERE/state.env"; export "$1=$2"; }

ROLE=efs-pty-demo-ec2
if ! aws iam get-role --role-name $ROLE >/dev/null 2>&1; then
  aws iam create-role --role-name $ROLE --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  aws iam attach-role-policy --role-name $ROLE --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  aws iam create-instance-profile --instance-profile-name $ROLE >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name $ROLE --role-name $ROLE
  sleep 10
fi
aws iam put-role-policy --role-name $ROLE --policy-name efs-rw --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"elasticfilesystem:ClientMount\",\"elasticfilesystem:ClientWrite\"],\"Resource\":\"$FS_ARN\",\"Condition\":{\"StringEquals\":{\"elasticfilesystem:AccessPointArn\":\"$AP_ARN\"}}}]}"

AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 --query Parameter.Value --output text)
MT_IP=$(aws efs describe-mount-targets --file-system-id $FS_ID --query "MountTargets[?SubnetId=='$SUBNET_A'].IpAddress" --output text)

cat > "$HERE/userdata.sh" <<EOF
#!/bin/bash
set -x
dnf install -y amazon-efs-utils vim-enhanced tmux htop
hostnamectl set-hostname agent-ec2
curl -fsSL -o /usr/local/bin/ttyd https://github.com/tsl0922/ttyd/releases/download/1.7.7/ttyd.aarch64
chmod +x /usr/local/bin/ttyd
mkdir -p /mnt/efs
echo "$FS_ID:/ /mnt/efs efs _netdev,tls,iam,accesspoint=$AP_ID,mounttargetip=$MT_IP 0 0" >> /etc/fstab
for i in 1 2 3 4 5 6; do mount /mnt/efs && break; sleep 5; done
cat > /home/ec2-user/.bashrc_demo <<'RC'
export PS1='\[\e[1;36m\][agent-ec2]\[\e[0m\] \u@\h:\w\$ '
cd /mnt/efs
RC
chown ec2-user /home/ec2-user/.bashrc_demo
cat > /etc/systemd/system/ttyd.service <<'UNIT'
[Unit]
Description=ttyd web terminal (localhost only)
After=network-online.target remote-fs.target
[Service]
User=ec2-user
WorkingDirectory=/mnt/efs
ExecStart=/usr/local/bin/ttyd -i 127.0.0.1 -p 7681 -W -b /ttyd -t fontSize=15 -t titleFixed=agent-ec2 bash --rcfile /home/ec2-user/.bashrc_demo
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now ttyd
EOF

if [ -z "${EC2_ID:-}" ]; then
  EC2_ID=$(aws ec2 run-instances --image-id $AMI --instance-type t4g.small \
    --subnet-id $SUBNET_A --security-group-ids $SG_CLIENT \
    --iam-instance-profile Name=$ROLE --user-data file://$HERE/userdata.sh \
    --metadata-options HttpTokens=required \
    --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=efs-pty-demo-agent}]' \
    --query 'Instances[0].InstanceId' --output text)
  save EC2_ID "$EC2_ID"
fi
echo "EC2_ID=$EC2_ID MT_IP=$MT_IP"
