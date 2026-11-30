# K8S 就绪性检查 v3.0.20261130.1 发布记录

- 权威主脚本：`readiness/k8sAvailCheck.sh`；兼容入口 `k8sAvailCheck.sh` 为符号链接。
- 权威 NodePool 子脚本：`cloud-k8s/aws-eks/lifecycle/v1.36 eks v1.13 karpenter/01eks_build/auto_build_nodepool.sh`。
- 版本化 OSS 前缀：`oss://download-thinkingdata/ta/tools/kubernetes/readiness/releases/v3.0.20261130.1/`。
- 主脚本 SHA256：`264f6725a7ca7e1804cec4ab0f6e0e30b13c8ef1453251b61ae18a3d57ad784f`。
- NodePool 子脚本 SHA256：`d16207befb7e0f788e496b023d2029b5ae29aa1bf4d59fa36cddae2922dae81e`；主脚本内置相同值。
- 已公开 HTTPS 下载两个版本化对象并与本地逐字节比对；`ta/tools/k8sAvailCheck.sh` 兼容地址已更新并回读相同 SHA；`ta/tools/auto_build_nodepool.sh` 内容不变。
- 本地整理工作区 19 个 Shell、60 个 Python 测试通过；此独立 Git 发布分支干净检出的 8 个 Shell 测试通过。Python 升级支持测试有既存 ResourceWarning，未将其描述为零警告。
- 本次没有连接集群，也没有操作 Kubernetes/AWS 资源。旧版本化对象未覆盖；旧的同名脚本路径从当前 Git 树移除，但其历史仍可通过 Git 提交访问。
