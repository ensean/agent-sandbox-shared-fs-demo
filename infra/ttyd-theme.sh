#!/bin/bash
# ttyd 终端配色与页面一致（深海蓝），字体稍大
set -e
mkdir -p /etc/systemd/system/ttyd.service.d
cat > /etc/systemd/system/ttyd.service.d/theme.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/local/bin/ttyd -i 127.0.0.1 -p 7681 -W -b /ttyd -t fontSize=14 -t "fontFamily=Menlo, Consolas, monospace" -t titleFixed=agent-ec2 -t 'theme={"background":"#0B1A2E","foreground":"#D6E4FF","cursor":"#5EEAD4","selectionBackground":"#1E3A66"}' bash -l
EOF
systemctl daemon-reload
systemctl restart ttyd
systemctl is-active ttyd
