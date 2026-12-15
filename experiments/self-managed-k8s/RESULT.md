# 自建 K8s（EC2 + kubeadm）Pod 挂载 EFS / S3 Files 验证结论

测试日期：2026-12-10，region ap-northeast-1，测试账号。测试资源已全部清理。

## 结论

自建 K8s 可以用 Helm 自装的 aws-efs-csi-driver（v3.6.0）通过静态 PV 同时挂 EFS 和 S3 Files，和 AgentCore Code Interpreter 沙箱读写同一份数据。凭证用**节点实例角色**最简单，可以直接用。用**自托管 OIDC + IRSA** 也能跑通，但要自己托管 OIDC 发现文档、手工给 DaemonSet 注入 token（或者部署 pod-identity-webhook）。实际有三个坑：S3 Files 默认 NFS 4.2 下 vim 保存报 E1509，改用 `nfsvers=4.1` 可以解决；NFS 的负向 lookup 缓存让"新建文件"在对端最多 45 s 后才看得到；没有 `s3:GetObject` 时读取不会失败，只是退回 NFS 读，速度变慢。

## 环境

| 项 | 值 |
|---|---|
| 节点 | 2 × t4g.medium（1 control-plane + 1 worker），Ubuntu 24.04 arm64，kernel 7.0，私有子网，只走 SSM |
| IMDS | IMDSv2 必需，HttpPutResponseHopLimit=2 |
| K8s | kubeadm v1.37.4，containerd 2.2.1，flannel |
| Helm | v3.22.2 |
| CSI 驱动 | chart `aws-efs-csi-driver` **4.6.0**，即 driver **v3.6.0**（3.x 最新版），内置 efs-utils 3.4.0。另外 chart 5.0.0 / driver 4.0.0 已经发布，本次没有测 |
| 安全组 | 新建一个节点互通 SG（只允许自引用），再附加已有的挂载点客户端 SG；没有任何公网入站规则 |

## 测试矩阵

| # | 测试 | 结果 | 关键数据 / 报错原文 |
|---|---|---|---|
| a | 实例角色凭证，静态 PV 同时挂 EFS + S3 Files | ✅ 成功 | Pod 从 apply 到 Ready 用了 5.2 s（含 2 s 拉镜像）。mount.log 记录 `Found credentials from IAM Role: <node-role>`。EFS PV 没加 `iam` 选项时根本不用 IAM，只看 SG 和文件系统策略（这个 EFS 没有 FS policy） |
| b | 去掉 `s3:GetObject/GetObjectVersion`（保留 ListBucket） | ✅ 仍能挂载，读取正确（md5 一致） | efs-proxy 报 `Failed to read data: S3Error(AccessDenied)` / `S3 read failed: S3 GetObject access denied`，之后退回 NFS 读。8 MiB 文件（S3 侧上传）读取从 0.19 s 变成 1.49 s；16 MiB 文件 0.47 s；Pod 写入的 8 MiB 文件从 0.12 s 变成 0.20 s；42 B 小文件不受影响（约 0 s）。周期性的 `S3 bucket accessible. ReadBypass enabled.` 检查仍然通过，所以每次大读都会先试 S3、失败后再回退。测完已恢复权限 |
| c | IRSA（自托管 OIDC） | ✅ 跑通（约 15 分钟） | Issuer 放在私有 S3 + CloudFront OAC 上；apiserver 加 `--service-account-issuer=https://<issuer>`；IAM 建 OIDC provider；手工 patch efs-csi-node DaemonSet，注入 projected token 和 `AWS_ROLE_ARN` / `AWS_WEB_IDENTITY_TOKEN_FILE`。验证时把实例角色上的挂载权限全部删掉，EFS（含 `iam` 选项）和 S3 Files 都能挂。CloudTrail 里 `AssumeRoleWithWebIdentity` 全部成功。**问题**：3 次挂载里有 2 次 S3 Files 的第一次 NodePublish 报 `mount.nfs4: access denied by server while mounting 127.0.0.1:/`，kubelet 重试后成功，Pod 约 10 s 后 Ready。这个问题实例角色模式下没出现，原因未查明 |
| d | Pod 内读写和 uid | ✅ | Pod 以 root 运行，写出的文件 `ls -ln` 显示 `1000 1000`，说明 AP 的 uid/gid 生效。S3 侧直接上传的对象在 Pod 里显示为 `0 0`、权限 644：uid 1000 的进程能读，不能改 |
| e | 跨端互通：Pod ↔ Code Interpreter（会话级挂载 EFS + S3 Files） | ✅ 双向可见 | CI 会话启动 2.1–2.3 s，沙箱内进程 uid 是 991，写出的文件显示为 1000。**覆盖写已存在的文件**：两个方向、两种文件系统都在 1 s 内可见。**新建文件、对端轮询等待**：Pod→CI 两种文件系统都是 14–15 s；CI→Pod 为 EFS 16 s / 45 s，S3 Files 46 s（默认挂载选项），S3 Files 加 `lookupcache=positive` 后 0 s。原因是 NFS 客户端缓存了"文件不存在"（negative dentry），`ls` 父目录或 open 已存在的文件不受影响 |
| f | vim 保存（xattr） | NFS 4.2 ❌ / 4.1 ✅ | S3 Files 默认 vers=4.2：`Vim(write):E1509: Error occurred when reading or writing extended attribute`（内容其实已写入，但报错）。PV 的 mountOptions 加 `nfsvers=4.1` 后不再报错。EFS 默认就是 4.1，没有这个问题 |
| g | Pod 视角的 mount | — | 都经 127.0.0.1 本地 efs-proxy（TLS）：EFS `127.0.0.1:/ on /mnt/efs type nfs4 (vers=4.1,...,port=20679)`；S3 Files `127.0.0.1:/ on /mnt/s3files type nfs4 (vers=4.2,...,port=20579)`。CI 沙箱里看到的形态相同，加了 nosuid,nodev |

## 推荐配置（占位符，不含账号/资源 ID）

### Helm

```bash
helm repo add aws-efs-csi-driver https://kubernetes-sigs.github.io/aws-efs-csi-driver/
helm upgrade --install aws-efs-csi-driver aws-efs-csi-driver/aws-efs-csi-driver \
  --version 4.6.0 -n kube-system \
  --set controller.replicaCount=1          # 只用静态 PV 时 controller 基本闲置
# 用 IRSA 时，可以给 node.serviceAccount.annotations 设置 eks.amazonaws.com/role-arn，
# 前提是集群里部署了 amazon-eks-pod-identity-webhook；否则用 manifests/irsa-node-patch.yaml 手工注入
```

### PV / PVC

见 `manifests/pv-pvc.yaml` 和 `manifests/pod.yaml`。要点：

- EFS：`volumeHandle: <EFS_FS_ID>::<EFS_AP_ID>`，`mountOptions: [tls, iam]`。TLS 默认已开启，写 `tls` 会出现 deprecated 警告，可以不写。要让 IAM 的 ClientMount/ClientWrite 真正生效，必须加 `iam`，或者给 EFS 配置要求 IAM 的 FS policy。
- S3 Files：`volumeHandle: s3files:<S3F_FS_ID>::<S3F_AP_ID>`，`mountOptions: [nfsvers=4.1, lookupcache=positive]`。
- 静态 PV 用 `storageClassName: ""` 加 `volumeName` 绑定；accessModes 用 `ReadWriteMany`。

### IAM 最小策略（节点角色或 IRSA node 角色）

```json
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":["elasticfilesystem:ClientMount","elasticfilesystem:ClientWrite"],
  "Resource":"arn:aws:elasticfilesystem:<REGION>:<ACCOUNT>:file-system/<EFS_FS_ID>",
  "Condition":{"StringEquals":{"elasticfilesystem:AccessPointArn":"<EFS_AP_ARN>"}}},
 {"Effect":"Allow","Action":["s3files:ClientMount","s3files:ClientWrite","s3files:ClientRootAccess"],
  "Resource":"arn:aws:s3files:<REGION>:<ACCOUNT>:file-system/<S3F_FS_ID>"},
 {"Effect":"Allow","Action":["s3:GetObject","s3:GetObjectVersion"],"Resource":"arn:aws:s3:::<S3F_BUCKET>/<PREFIX>/*"},
 {"Effect":"Allow","Action":"s3:ListBucket","Resource":"arn:aws:s3:::<S3F_BUCKET>"},
 {"Effect":"Allow","Action":["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogStreams","cloudwatch:PutMetricData"],"Resource":"*"}
]}
```

本次测试用的是 `Resource: "*"` 的宽策略，上面按 AP / 前缀收窄的写法**没有逐条实测**，上线前应该再验证一遍。最后一条是 efs-utils 的 CloudWatch 日志和指标权限（相当于 `AmazonElasticFileSystemsUtils`）。如果不需要，可以在 Helm 里关掉 s3files/efs 的 CloudWatch 开关。不加这条也不影响挂载，只会刷 WARN 日志。实例角色模式下还要加上 `AmazonSSMManagedInstanceCore`（只用于登录节点）。

### IRSA（自托管 OIDC）步骤

1. 建私有 S3 桶，前面挂 CloudFront（OAC）。上传 `/.well-known/openid-configuration`，其中 `jwks_uri` 改成 `https://<issuer>/openid/v1/jwks`（apiserver 默认会写成内网地址 `https://<cp-ip>:6443/...`，要么手改，要么给 apiserver 加 `--service-account-jwks-uri`），再上传 `/openid/v1/jwks`（取自 `kubectl get --raw /openid/v1/jwks`）。
2. kube-apiserver 静态 Pod 加 `--service-account-issuer=https://<issuer>`，放在第一位；原来的 `https://kubernetes.default.svc.cluster.local` 保留在第二位，用来校验旧 token。
3. `aws iam create-open-id-connect-provider --url https://<issuer> --client-id-list sts.amazonaws.com`。
4. 角色信任策略：`<issuer>:aud = sts.amazonaws.com`，`<issuer>:sub = system:serviceaccount:kube-system:efs-csi-node-sa`。
5. 给 efs-csi-node 注入 token 和环境变量：`kubectl -n kube-system patch ds efs-csi-node --patch-file manifests/irsa-node-patch.yaml`（Helm 升级会覆盖这个 patch，长期应该部署 pod-identity-webhook，或者改 chart values）。

## 坑和注意事项

1. **E1509**：S3 Files 默认 NFS 4.2，vim 保存已有文件时报 xattr 错误。PV 加 `nfsvers=4.1` 解决。EFS 不受影响。
2. **新文件可见延迟**：轮询"文件是否出现"会被 NFS negative lookup 缓存拖慢，实测 14–46 s。读取端加 `lookupcache=positive` 可以降到约 0 s，但 CI 沙箱侧的挂载选项改不了（Pod→CI 方向仍然约 15 s）。协作协议最好用"先建好文件再覆盖写"，或者让对端 `ls` 一下父目录、用任务完成通知代替轮询。覆盖写已有文件的场景在 1 s 内可见。
3. **S3 直读依赖 `s3:GetObject`**：没有这个权限不会报错，只会退回 NFS 读，大文件读慢 2–8 倍，日志会一直刷 AccessDenied。
4. **读缓存默认关闭**：驱动检测到 `CSI_NODE_MEMORY_LIMIT`（取 node 插件容器的内存 limit，未设置时取节点可分配内存）小于 30 GiB，就自动加 `nos3readcache`。这关掉的是本地 readahead 缓存，不影响 S3 直读。想开就要用 ≥32 GiB 内存的节点，并且容器 limit 足够大。
5. **EFS 不加 `iam` 选项就不用 IAM**：实例角色或 IRSA 上的 `elasticfilesystem:Client*` 权限此时不起作用，访问控制只靠安全组。如果要用 IAM 收口，加 `iam` 选项，或者配置 FS policy。
6. **IMDS hop limit**：node 插件是 hostNetwork，hop=1 也能拿到凭证。controller 和业务 Pod 走 Pod 网络，需要 hop=2（本次按 2 配置）。如果不希望业务 Pod 拿到节点角色凭证，应该用 IRSA 并把 hop 设为 1，这一点本次未验证。
7. **AP 下的 uid**：Pod 和沙箱写的文件都是 1000:1000。S3 侧直接上传的对象显示为 0:0、权限 644，uid 1000 的进程只能读不能改。
8. 日志里的无害警告：`Could not start amazon-efs-mount-watchdog, unrecognized init system`（驱动自带 watchdog）、`Use of 'tls' under mountOptions is deprecated`、IRSA 下的 `Credential expiration ... is not valid ISO-8601`（watchdog 退回固定的证书刷新间隔），以及缺 CloudWatch 权限时的 PutMetricData / CreateLogGroup AccessDenied。

## 遗留问题

- IRSA 模式下 S3 Files 第一次 NodePublish 偶发 `access denied by server`（2/3 次），重试后成功。STS 调用全部成功，efs-proxy 日志里没有错误，原因未定位。建议用 driver 4.0.0 复测，或者开 `debugLogs` 再查。
- 收窄到 AP / 前缀的 IAM 策略没有实测。
- driver 4.0.0（chart 5.0.0）新增了经 endpoint / ARN 挂载，本次没有测试。
- 没测 hop limit=1 + IRSA 下业务 Pod 无法拿到节点凭证这种隔离方式。

## 目录内文件

- `node-userdata.sh`：节点 user-data（containerd + kubeadm）
- `manifests/pv-pvc.yaml`、`manifests/pod.yaml`：静态 PV/PVC 和测试 Pod（占位符）
- `manifests/irsa-node-patch.yaml`：IRSA 手工注入 patch（占位符）
- `ci_cross_test.py`：Code Interpreter 会话级挂载，跨端可见性测试脚本（参数传入 ARN）
