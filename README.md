# Agent Sandbox Demo：共享文件系统 × AgentCore Code Interpreter

演示一个文件系统同时挂载到 **Agent 运行时（EC2）** 和 **AgentCore Code Interpreter 沙箱**，并对比 Amazon EFS 与 Amazon S3 Files。

页面有两个 tab：

- **Agent 报表演示**（默认）：Agent 把 CSV 放进共享文件系统 → 大模型写 Python → 沙箱读 CSV、生成 HTML 报表写回同一文件系统 → Agent 从自己的挂载点读出报表。内置 3 份电商示例数据（订单、库存、流量漏斗），也可上传 CSV。与 demo 无关的需求会被拒绝，且不会启动沙箱。
- **文件系统操作**：左边是 EC2 上的真终端（ttyd，`vi` / `tail -f` 可用），右边是沙箱命令行（每条命令一次 `executeCommand`），右下角用 S3 API 列 S3 Files 背后的 bucket，观察约 60 秒的导出延迟。

## 架构

```
浏览器 ──HTTPS──> CloudFront ──VPC origin──> Agent EC2（私有子网，:8080 只放 CloudFront 前缀列表）
                                              ├─ demoapp（aiohttp，登录鉴权，调用 Bedrock / Code Interpreter / S3）
                                              ├─ ttyd（127.0.0.1:7681，demo 用户：无 sudo、iptables 禁止访问 IMDS）
                                              ├─ /mnt/efs      ← EFS Access Point /demo
                                              └─ /mnt/s3files  ← S3 Files Access Point /demo（nfsvers=4.1，见下文）
Code Interpreter 自建沙箱（VPC 模式）：会话级挂载同样的两个 Access Point 到 /mnt/efs、/mnt/s3files
```

## 目录

| 路径 | 说明 |
|-|-|
| `app/server.py` | Web 服务：登录、tab 外壳、沙箱命令 API、S3 列表、Agent 任务 API、ttyd 反向代理 |
| `app/agent.py` | Agent 逻辑：示例 CSV 生成、提示词（含话题限制）、生成代码→沙箱执行→失败重试 |
| `app/shell.html` / `agent.html` / `index.html` | 外壳 tab、Agent 报表页、文件系统操作页 |
| `app/config.example.json` | 配置模板；实际的 `config.json` 由 `infra/web.sh` 生成，不入库 |
| `infra/setup.sh` | EFS + Access Point、安全组、沙箱执行角色、代码 bucket |
| `infra/s3files.sh` | S3 Files：版本化 bucket、桶访问角色、文件系统、挂载点、Access Point |
| `infra/ec2.sh` | Agent EC2（AL2023 arm64）、实例角色、ttyd、挂 EFS |
| `infra/web.sh` | EC2 角色补权限、访问密码（SSM SecureString）、Web 安全组、生成 `config.json` |
| `infra/deploy-app.sh` | 上传代码并经 SSM 部署；首次加 `provision` 参数 |
| `infra/cloudfront.sh` | CloudFront VPC origin + 分发 |
| `infra/provision-ec2.sh` / `ttyd-theme.sh` | 在 EC2 上执行的初始化脚本 |
| `tests/` | 经 CloudFront 的端到端自测（双挂载读写、Agent 报表、话题限制、截图） |
| `experiments/` | 早期方案：沙箱内常驻 pty、AgentCore Runtime WebSocket pty（未部署） |

## 部署

前提：AWS CLI v2（含 `s3files`、`bedrock-agentcore` 命令）、Python 3.12（`boto3` `aiohttp` `websockets`）、session-manager-plugin；账号已开通 Bedrock 上所用模型（`MODEL_ID`）的调用权限。

```bash
export AWS_PROFILE_NAME=<你的 CLI profile> REGION=ap-northeast-1
export MODEL_ID=<Bedrock 推理配置 ID>   # 写入 config.json 的 model_id，并据此生成 EC2 角色的 bedrock:InvokeModel 权限
export VPC=vpc-xxx SUBNET_A=subnet-private-xxx SUBNET_C=subnet-yyy   # SUBNET_A 需为私有子网（经 NAT 出网）

# 可选：空账号只有默认 VPC 公有子网时，先建一个经 NAT 出网的私有子网，输出的 PRIVATE_SUBNET 用作 SUBNET_A
#   VPC=vpc-xxx PUB_SUBNET=<同可用区的公有子网> AZ_ID=apne1-az4 bash infra/network.sh

bash infra/setup.sh          # EFS、安全组、沙箱执行角色、代码 bucket
bash infra/ci.sh             # VPC 模式的 Code Interpreter
bash infra/ec2.sh            # Agent EC2（私有子网，无公网 IP）
bash infra/s3files.sh        # S3 Files
bash infra/web.sh            # EC2 权限、访问密码、Web 安全组、config.json
bash infra/deploy-app.sh provision
bash infra/cloudfront.sh     # 输出访问地址
aws ssm get-parameter --name /efs-pty-demo/password --with-decryption --query Parameter.Value --output text
```

之后改代码只需 `bash infra/deploy-app.sh`。所有资源 ID 记录在 `infra/state.env`（已 gitignore）。

## Go 版后端

`app-go/` 是与 `app/server.py`、`app/agent.py` 接口完全一致的 Go 实现（前端页面共用 `app/*.html`，编译时用 `go:embed` 打包），单个静态二进制、无运行时依赖：

| 文件 | 说明 |
|-|-|
| `app-go/main.go` | HTTP 服务、登录鉴权、页面、沙箱命令行和 S3 列表 API；ttyd 用 `httputil.ReverseProxy` 反向代理（原生支持 WebSocket） |
| `app-go/sandbox.go` | Code Interpreter 会话管理：会话级挂载 EFS + S3 Files，`executeCommand` / `executeCode`，读取事件流时同时检查 `IsError` 和 `stream.Err()` |
| `app-go/agent.go` | Agent 任务：数据预览（UTF-8 / GBK）、Bedrock Converse 生成代码、沙箱执行与失败重试、话题拒绝 |
| `app-go/samples.go` | 3 份电商示例 CSV 生成 |

依赖 `aws-sdk-go-v2`（`bedrockagentcore` 需 Go ≥ 1.24，`GOTOOLCHAIN=auto` 会自动下载）。

```bash
bash app-go/build.sh            # vet + 交叉编译 linux/arm64 → app-go/bin/demoapp-linux-arm64
(cd app-go && go test ./...)    # 单元测试
bash infra/deploy-go.sh         # 编译、上传并把 EC2 上的 demoapp 服务切到 Go 版
bash infra/deploy-go.sh python  # 切回 Python 版
```

## 安全设计

- 不开任何公网入站：CloudFront 经 VPC origin 访问私有子网里的 EC2，Web 安全组只放 CloudFront origin-facing 托管前缀列表。
- 访问密码存在 SSM SecureString，登录后发 HMAC 签名的 HttpOnly cookie（12 小时）；未登录的 API 和终端 WebSocket 一律 401。
- 网页终端以 `demo` 用户运行：没有 sudo，iptables 禁止访问 IMDS，拿不到 EC2 角色凭证；Web 应用以另一个用户 `demoapp` 运行。
- 沙箱执行角色只有文件系统挂载权限；EC2 角色只能调用指定的一个模型和指定的 Code Interpreter。
- 大模型生成的报表以 `Content-Security-Policy: sandbox` 返回，在浏览器里是独立的 opaque origin，读不到站点 cookie。
- 话题限制靠系统提示词实现，不是硬隔离；真正兜底的是上面的权限边界。

## 实测要点

- EC2 写入、沙箱读取：EFS 和 S3 Files 都是立即可见（约 0.2 秒）。
- S3 Files 写入后约 60 秒（文件停止写入后）才出现在 S3 bucket 里；EFS 没有这一层。
- 100 个沙箱会话同时挂同一个 EFS Access Point 读取：全部成功，每个会话约占 1 个 EFS 连接。
- S3 Files 用默认 NFS 4.2 挂载时，AL2023 的 vim 9.2（`+xattr`）保存已有文件会报 `E1509`（扩展属性读写失败）；EC2 上改用 `nfsvers=4.1` 挂载即可。沙箱的挂载版本由服务决定。
- `CreateCodeInterpreter` 时就配置挂载的话，执行角色需要 `elasticfilesystem:DescribeAccessPoints` / `DescribeMountTargets`；只在启动会话时挂载则不需要（本 demo 采用后者）。
- 每个 Agent 任务启动一个新沙箱会话，结束即停止；沙箱按实际 CPU 和峰值内存按秒计费。

## 清理

按创建的逆序删除：CloudFront 分发 → VPC origin → EC2 → S3 Files（Access Point、挂载点、文件系统）→ EFS（Access Point、挂载点、文件系统）→ Code Interpreter → 安全组 → IAM 角色 → bucket → SSM 参数。资源 ID 见 `infra/state.env`。
