# Agent Sandbox Demo：共享文件系统 × AgentCore Code Interpreter

把同一个文件系统同时挂载到 **Agent 运行时（EC2）** 和 **Amazon Bedrock AgentCore Code Interpreter 沙箱**，并对比 **Amazon EFS** 和 **Amazon S3 Files** 两种共享存储。

典型场景：Agent 把数据、技能（Skill）放在共享文件系统里，需要执行代码时启动沙箱，沙箱直接读写同一份文件，产物写回后 Agent 立刻能读到，不需要在两边之间上传下载。

页面有两个 tab：

- **Agent 报表演示**（默认）：Agent 把 CSV 放进共享文件系统 → 大模型写 Python → 沙箱用 pandas 读全量 CSV、画图、把 HTML 报表写回同一个文件系统 → Agent 从自己的挂载点读出报表并展示。
  - 内置 3 份电商示例数据（订单明细、商品库存、流量转化漏斗），也可以上传自己的 CSV（≤ 30 MB，UTF-8 / GBK 均可）。
  - 页面实时显示每一步：Agent 读文件、大模型生成的代码、沙箱执行输出、当前所处阶段。
  - 与 demo 无关的需求（闲聊、打听凭证、读写其他文件等）会被拒绝，且不会启动沙箱。
- **文件系统操作**：
  - 左：EC2 上的真终端（ttyd），`vi` / `tail -f` / `top` 都可用。
  - 右上：沙箱命令行，每条命令一次 `executeCommand`，可切换工作目录、一键新开沙箱会话。
  - 右下：用 S3 API 列 S3 Files 背后的 bucket，直观看到约 60 秒的导出延迟（EFS 没有这一层）。

## 架构

```
浏览器 ──HTTPS──> CloudFront ──VPC origin──> Agent EC2（私有子网，无公网 IP，:8080 只放 CloudFront 前缀列表）
                                              ├─ demoapp：Web 后端（Go 或 Python 二选一，接口相同）
                                              │    登录鉴权 / 调用 Bedrock、Code Interpreter、S3 / 反向代理 ttyd
                                              ├─ ttyd：127.0.0.1:7681，demo 用户（无 sudo、iptables 禁止访问 IMDS）
                                              ├─ /mnt/efs      ← EFS Access Point /demo
                                              └─ /mnt/s3files  ← S3 Files Access Point /demo（nfsvers=4.1）
                                                                      ↕ 自动同步
                                                                 S3 bucket 前缀 demo/

Code Interpreter 自建沙箱（VPC 模式）：启动会话时挂载同样的两个 Access Point 到 /mnt/efs、/mnt/s3files
```

Agent 报表的执行流程：

1. Agent（EC2）从自己的挂载点读取 CSV **前 15 行和总行数**作为预览（不是全量数据），连同分析需求发给大模型。
2. 大模型返回一段 Python；需求无关时只返回 `REFUSE: ...`，Agent 直接结束。
3. 拿到代码后才启动一个新的沙箱会话（同时挂载 EFS 和 S3 Files），用 `executeCode` 执行。代码在沙箱里读全量 CSV，统计和画图都由 pandas / matplotlib 完成。
4. 报表写到 `reports/`。没生成或执行出错时，把报错发回大模型修正，最多 3 次。
5. Agent 从自己的挂载点读到报表，前端展示；任务结束后停止沙箱会话。

## 目录

| 路径 | 说明 |
|-|-|
| `app-go/` | **Go 版后端**（当前推荐），单个静态二进制，前端页面编译时用 `go:embed` 打包 |
| `app/server.py`、`app/agent.py` | Python 版后端（aiohttp + boto3），接口与 Go 版完全一致 |
| `app/shell.html` / `agent.html` / `index.html` | 前端：tab 外壳、Agent 报表页、文件系统操作页（纯 HTML + 原生 JS，两种后端共用） |
| `app/config.example.json` | 配置模板；实际 `config.json` 由 `infra/web.sh` 生成，不入库 |
| `infra/network.sh` | （可选）空账号只有公有子网时，建经 NAT 出网的私有子网 |
| `infra/setup.sh` | EFS + Access Point、安全组、沙箱执行角色、代码 bucket |
| `infra/ci.sh` | VPC 模式的 Code Interpreter |
| `infra/ec2.sh` | Agent EC2（AL2023 arm64，私有子网）、实例角色、ttyd、挂 EFS |
| `infra/s3files.sh` | S3 Files：版本化 bucket、桶访问角色、文件系统、挂载点、Access Point |
| `infra/web.sh` | EC2 角色权限、访问密码（SSM SecureString）、Web 安全组、生成 `config.json` |
| `infra/deploy-app.sh` | 上传前端和 Python 后端并经 SSM 部署；首次加 `provision` 完成 EC2 初始化 |
| `infra/deploy-go.sh` | 编译 Go 版、上传并把 EC2 上的服务切到 Go；加 `python` 切回 Python 版 |
| `infra/cloudfront.sh` | CloudFront VPC origin + 分发 |
| `infra/provision-ec2.sh`、`ttyd-theme.sh` | 在 EC2 上执行的初始化脚本（挂 S3 Files、建受限用户、装依赖、起服务） |
| `tests/` | 经 CloudFront 的端到端测试：双挂载读写、Agent 报表、话题限制、截图 |
| `experiments/self-managed-k8s/` | 自建 K8s（kubeadm）Pod 挂载 EFS / S3 Files 的实测结论和可复用 manifest |
| `experiments/` 其他 | 早期方案：沙箱内常驻 pty、AgentCore Runtime WebSocket pty（未部署） |

## 部署

前提：

- AWS CLI v2（含 `s3files`、`bedrock-agentcore` 命令）、session-manager-plugin、Python 3.12（跑测试用：`boto3` `aiohttp` `websockets`）。
- 编译 Go 版需要 Go；`bedrockagentcore` SDK 要求 Go ≥ 1.24，设置 `GOTOOLCHAIN=auto` 会自动下载。
- 账号已开通 Bedrock 上所用模型的调用权限。

```bash
export AWS_PROFILE_NAME=<你的 CLI profile> REGION=ap-northeast-1
export MODEL_ID=<Bedrock 推理配置 ID>    # 必填：写入 config.json，并据此生成 EC2 角色的 bedrock:InvokeModel 权限
export VPC=vpc-xxx SUBNET_A=subnet-private-xxx SUBNET_C=subnet-yyy   # SUBNET_A 需为私有子网（经 NAT 出网）

# 可选：空账号只有默认 VPC 的公有子网时，先建私有子网 + NAT，输出的 PRIVATE_SUBNET 用作 SUBNET_A
#   VPC=vpc-xxx PUB_SUBNET=<同可用区的公有子网> AZ_ID=apne1-az4 bash infra/network.sh

bash infra/setup.sh                  # EFS、安全组、沙箱执行角色、代码 bucket
bash infra/ci.sh                     # VPC 模式的 Code Interpreter
bash infra/ec2.sh                    # Agent EC2
bash infra/s3files.sh                # S3 Files
bash infra/web.sh                    # EC2 权限、访问密码、Web 安全组、config.json
bash infra/deploy-app.sh provision   # EC2 初始化，先以 Python 版启动
bash infra/deploy-go.sh              # 切到 Go 版（可选，推荐）
bash infra/cloudfront.sh             # 输出访问地址（部署约 5~10 分钟）

aws ssm get-parameter --name /efs-pty-demo/password --with-decryption --query Parameter.Value --output text   # 访问码
```

所有资源 ID 记录在 `infra/state.env`（已 gitignore）。之后更新：

```bash
bash infra/deploy-go.sh          # 更新 Go 版（前端页面也会一起打包进去）
bash infra/deploy-app.sh         # 更新 Python 版和前端文件
bash infra/deploy-go.sh python   # 从 Go 版切回 Python 版
```

### 配置

`config.json`（模板见 `app/config.example.json`）：

| 字段 | 说明 |
|-|-|
| `region`、`ci_id` | Region 和 Code Interpreter ID |
| `efs_ap_arn` / `efs_fs_arn` | EFS Access Point / 文件系统 ARN |
| `s3f_ap_arn` / `s3f_fs_arn` / `s3f_bucket` / `s3f_prefix` | S3 Files Access Point / 文件系统 ARN、背后的 bucket 和前缀 |
| `password_param` | 访问码所在的 SSM 参数名 |
| `model_id` | 生成代码用的 Bedrock 推理配置 ID；也可用环境变量 `MODEL_ID` 覆盖。两处都没有时程序启动即报错 |

### Go 版后端

| 文件 | 说明 |
|-|-|
| `app-go/main.go` | HTTP 服务、登录鉴权、页面、沙箱命令行和 S3 列表 API；ttyd 用 `httputil.ReverseProxy` 反向代理（原生支持 WebSocket） |
| `app-go/sandbox.go` | Code Interpreter 会话管理：会话级挂载 EFS + S3 Files，`executeCommand` / `executeCode`；读取事件流时同时检查 `IsError` 和 `stream.Err()` |
| `app-go/agent.go` | Agent 任务：CSV 预览（UTF-8 / GBK）、Bedrock Converse 生成代码、沙箱执行与失败重试、话题拒绝 |
| `app-go/samples.go` | 3 份电商示例 CSV 生成 |

```bash
bash app-go/build.sh            # go vet + 交叉编译 linux/arm64 → app-go/bin/demoapp-linux-arm64
(cd app-go && go test ./...)    # 单元测试
```

### 端到端测试

```bash
PW=<访问码>; URL=https://<cloudfront 域名>
python3 tests/e2e_cf.py    $URL "$PW"   # EC2 终端里 vi 写 EFS / S3 Files → 沙箱读取，观察 S3 导出延迟
python3 tests/e2e_agent.py $URL "$PW"   # 两种文件系统各跑一次 Agent 报表
python3 tests/e2e_guard.py $URL "$PW"   # 话题限制：无关需求被拒且不开沙箱
```

## 安全设计

- **不开任何公网入站**：CloudFront 经 VPC origin 访问私有子网里的 EC2；EC2 没有公网 IP，Web 安全组只放 CloudFront origin-facing 托管前缀列表；运维走 SSM。
- **登录**：访问码存在 SSM SecureString，登录后发 HMAC 签名的 HttpOnly cookie（12 小时）；未登录的 API 和终端 WebSocket 一律 401。
- **受限终端**：网页终端以 `demo` 用户运行，没有 sudo，iptables 禁止访问 IMDS，拿不到 EC2 角色凭证；Web 后端以另一个用户 `demoapp` 运行。
- **最小权限**：沙箱执行角色只有文件系统挂载权限（沙箱里的代码能拿到这个角色的凭证，所以不给数据权限）；EC2 角色只能调用配置的那一个模型和指定的 Code Interpreter。
- **报表隔离**：大模型生成的报表以 `Content-Security-Policy: sandbox` 返回，在浏览器里是独立的 opaque origin，读不到站点 cookie。
- 话题限制靠系统提示词实现，不是硬隔离；真正兜底的是上面的权限边界。

## 实测要点

| 场景 | EFS | S3 Files |
|-|-|-|
| EC2 写入 → 沙箱读取 | 约 0.2 秒 | 约 0.2 秒（通过文件系统读） |
| 写入后出现在 S3 bucket | — | 文件停止写入后约 60 秒 |
| 100 个沙箱会话同时挂载同一 Access Point 读取 | 全部成功，每会话约占 1 个连接 | 未测 |
| 带两个挂载的沙箱会话启动 | 约 2–2.7 秒 | 同左 |
| Agent 报表（3,000 行订单 / 10 万行销售） | 30–42 秒，其中大模型生成代码占 20–35 秒，沙箱执行约 3 秒 | 同左 |

注意事项：

- **S3 Files 与 vim**：S3 Files 默认以 NFS 4.2 挂载，但不支持 4.2 的用户自定义扩展属性（xattr）；AL2023 的 vim 9.2（`+xattr`）保存已有文件时会报 `E1509`。客户端挂载选项加 `nfsvers=4.1` 即可（本 demo 的 EC2 和 K8s PV 都这样配置）。沙箱侧挂载版本由服务决定，沙箱里不要用 vim、`cp --preserve=xattr` 这类工具改 S3 Files 上的已有文件。
- **S3 Files 并发修改**：同一文件在 S3 和文件系统两侧都被修改时以 S3 为准，文件系统侧版本移到 `.s3files-lost+found-<fs-id>`。
- **挂载时机与权限**：`CreateCodeInterpreter` 时就配置挂载的话，执行角色还需要 `elasticfilesystem:DescribeAccessPoints` / `DescribeMountTargets`；只在启动会话时挂载则不需要（本 demo 采用后者，一个解释器即可按需挂不同 Access Point）。
- **只读**：挂载配置里没有只读开关，只读要靠执行角色不给 `ClientWrite`，并且 EFS 必须配文件系统策略。
- **沙箱运行时**：Python 3.12；`executeCode` 的 JavaScript / TypeScript 由 Deno 执行（受权限限制，不支持 `require`），需要 Node 时用 `executeCommand` 调 `node`。
- **计费**：沙箱按实际 CPU 和峰值内存按秒计费；每个 Agent 任务一个新会话，结束即停止。

## 自建 K8s 挂载

`experiments/self-managed-k8s/` 记录了在 EC2 上用 kubeadm 搭建的 K8s 里，用 Helm 自装 aws-efs-csi-driver（v3.x）通过静态 PV 让 Pod 同时挂 EFS 和 S3 Files，并与沙箱双向读写的实测。要点：

- 凭证用节点实例角色最简单；自托管 OIDC + IRSA 也能跑通。
- PV 建议的挂载选项：EFS 用 `tls`、`iam`（不加 `iam` 时不走 IAM 鉴权）；S3 Files 加 `nfsvers=4.1`；需要及时看到对端新建文件的卷加 `lookupcache=positive`。
- 覆盖写已存在的文件两端 1 秒内可见；**新建文件**因 NFS 缓存了"文件不存在"，对端可能要十几秒才看到。
- 节点角色保留 `s3:GetObject`，否则 S3 Files 大文件读会退回 NFS 变慢。

详见 `experiments/self-managed-k8s/RESULT.md`，可复用的 PV / Pod / IRSA patch 在 `manifests/`。

## 清理

资源 ID 见 `infra/state.env`，按创建的逆序删除：

1. CloudFront 分发（先 disable 再删）→ VPC origin
2. Agent EC2 → 实例配置文件和 IAM 角色
3. S3 Files：Access Point → 挂载点 → 文件系统 → 桶访问角色
4. EFS：Access Point → 挂载点 → 文件系统
5. Code Interpreter → 沙箱执行角色
6. 安全组
7. bucket（代码 bucket、S3 Files 的版本化 bucket，需先删全部版本）
8. SSM 参数 `/efs-pty-demo/password`
9. 用过 `network.sh` 的话：NAT 网关 → 释放 EIP → 路由表 → 私有子网
