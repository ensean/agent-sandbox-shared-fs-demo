#!/bin/bash
# 在 Agent EC2 上执行：挂 S3 Files、建受限 demo 用户跑 ttyd、部署演示 Web 应用
set -euxo pipefail
BUCKET="$1"; S3F_ID="$2"; S3F_AP_ID="$3"; S3F_MT_IP="$4"; REGION=ap-northeast-1

dnf install -y amazon-efs-utils python3.12 python3.12-pip iptables-nft >/dev/null
rpm -q amazon-efs-utils
python3.12 -m pip install -q --upgrade botocore boto3 aiohttp

# 1) S3 Files 挂到 /mnt/s3files
mkdir -p /mnt/s3files
if ! mountpoint -q /mnt/s3files; then
  grep -q /mnt/s3files /etc/fstab || echo "$S3F_ID:/ /mnt/s3files s3files _netdev,nfsvers=4.1,accesspoint=$S3F_AP_ID,mounttargetip=$S3F_MT_IP 0 0" >> /etc/fstab
  mount /mnt/s3files
fi
mount | grep -E "/mnt/(efs|s3files)"

# 2) 受限终端用户：无 sudo，禁止访问 IMDS（拿不到 EC2 角色凭证）
id demo >/dev/null 2>&1 || useradd -m -s /bin/bash demo
DEMO_UID=$(id -u demo)
iptables -C OUTPUT -d 169.254.169.254 -m owner --uid-owner $DEMO_UID -j REJECT 2>/dev/null || \
  iptables -A OUTPUT -d 169.254.169.254 -m owner --uid-owner $DEMO_UID -j REJECT
cat > /etc/systemd/system/demo-imds-block.service <<UNIT
[Unit]
Description=block IMDS for demo user
After=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'iptables -C OUTPUT -d 169.254.169.254 -m owner --uid-owner $DEMO_UID -j REJECT || iptables -A OUTPUT -d 169.254.169.254 -m owner --uid-owner $DEMO_UID -j REJECT'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
cat > /home/demo/.bashrc <<'RC'
export PS1='\[\e[1;36m\][agent-ec2]\[\e[0m\] \u@\h:\w\$ '
alias ll='ls -la'
cd /mnt/efs
echo "EFS -> /mnt/efs    S3 Files -> /mnt/s3files"
RC
chown demo:demo /home/demo/.bashrc
cat > /etc/systemd/system/ttyd.service <<'UNIT'
[Unit]
Description=ttyd web terminal (localhost only, demo user)
After=network-online.target remote-fs.target demo-imds-block.service
[Service]
User=demo
WorkingDirectory=/mnt/efs
ExecStart=/usr/local/bin/ttyd -i 127.0.0.1 -p 7681 -W -b /ttyd -t fontSize=15 -t titleFixed=agent-ec2 bash -l
Restart=always
[Install]
WantedBy=multi-user.target
UNIT

# 3) 演示 Web 应用（以 demoapp 用户运行，可以用实例角色）
id demoapp >/dev/null 2>&1 || useradd -r -m -s /sbin/nologin demoapp
mkdir -p /opt/demoapp
for f in server.py agent.py index.html agent.html shell.html config.json; do aws s3 cp --quiet --region $REGION s3://$BUCKET/app/$f /opt/demoapp/$f; done
chown -R demoapp /opt/demoapp
cat > /etc/systemd/system/demoapp.service <<'UNIT'
[Unit]
Description=EFS / S3 Files demo web
After=network-online.target ttyd.service
[Service]
User=demoapp
WorkingDirectory=/opt/demoapp
Environment=HOST=0.0.0.0 PORT=8080
ExecStart=/usr/bin/python3.12 /opt/demoapp/server.py
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now demo-imds-block
systemctl restart ttyd
systemctl enable --now demoapp
systemctl restart demoapp
sleep 3
systemctl is-active ttyd demoapp
curl -s http://127.0.0.1:8080/healthz; echo
sudo -u demo curl -s -m 3 http://169.254.169.254/latest/meta-data/ && echo "IMDS REACHABLE (bad)" || echo "IMDS blocked for demo: ok"
sudo -u demo sudo -n true 2>/dev/null && echo "demo HAS sudo (bad)" || echo "demo no sudo: ok"
