# Network Operator 集成设计（首版草案）

本文定义拟新增的接口与验收条件，不是可执行的 playbook。现有安装流程不变。依据：[四机验证报告](04-四机32卡H100网络性能验证报告.md)、[手工部署基线](02-Network-Operator离线部署手册.md)。

## 1. 首版范围与所有权

首版采用独立入口，默认关闭。启用后优先 IPvlan；需要独立 PCI 功能时选 hostdev。both 仅表示两套资源和网络定义同时存在，不承诺两套作业同时满载或带宽隔离。只对已验证的 Calico + containerd + 主机 OFED 环境开放首轮写入；其他组合先输出检查报告。不要安装第二套驱动，不切换 eSwitch、IOMMU，不配置物理网络 IP、路由、绑定、QoS 或固件。

| 功能 | 首版管理者 | 冲突处理 |
|---|---|---|
| 主 CNI、GPU 插件 | 现有 cni、device-plugin 角色 | 不修改、不重启 |
| Multus、二级 CNI 二进制 | 新装由 NicClusterPolicy 管理，已有合适的 Multus 仅复用 | 结合 `enable_multus` 与实际 DS、主机文件检查；不允许两个写入方 |
| 共享 HCA | 现有 device-plugin；已由外部策略管理的节点只验收 | 新策略不渲染 rdmaSharedDevicePlugin，逐节点检查，重复注册或缺失则停止 |
| VF 数量、MTU | 默认只核对已有 VF；显式选择后才由节点角色管理 | 已有外部 VF 管理者、数量不符或正在使用时不接管 |
| VF 资源池 | NicClusterPolicy.sriovDevicePlugin | 只匹配目标计算 PF 下的 VF；同名 PF 池、其他 SR-IOV 插件有交集时停止 |
| IPAM | 独立 Whereabouts v0.9.4 | 已安装则核实版本、路径、作用域及回收控制器，不重复安装 |
| 网络定义 | IPvlan 直接建 NAD；VF 建 HostDeviceNetwork | 生成的 VF NAD 仅检查，不额外 apply；不接管同名未知对象 |
| MPIJob、NCCL | 可选验收工具 | 不自动装 MPI Operator、不创建占用 GPU 的作业，不改变平台准入规则 |

**存量环境最容易误操作的四处：**

1. `playbook/roles/cni/tasks/main.yaml` 受 `enable_multus` 控制。关闭这个变量不会卸载已有 DS；开启也不证明节点已经部署成功。Operator 管理时，后续重跑主 CNI 也必须阻止重复安装。`playbook/k8s-cni-switch.yaml` 会处理旧 Multus manifest，切换前必须单独检查，不能用它迁移所有权。
2. `playbook/k8s-node-labels.yaml` 把 `has_rdma=true` 映射为 `rdma=true`，旧共享 DS 按该标签选节点。它是能力标签，不是新组件授权。不得自动删改该标签。现场 node221 由 NicNodePolicy 管理，重跑标签任务可能把旧插件调度回来；应在标签写入和旧插件部署入口检查策略覆盖范围，发现交集报错而不是改标签。
3. `playbook/roles/device-plugin/defaults/main.yaml` 中 `device_plugin_rdma` 默认开启，手工 `device_plugins` 还可显式选择 rdma。当前 `rdma_device_ids` 默认 101b、a2dc，不是本次的 1021。只在站点覆盖，不全局替换。旧插件变量属于 role 作用域，新角色不假定能读取，复用时以实际 DS、ConfigMap、节点资源为准。
4. 现有共享模板只按厂商和型号筛选，无法区分同型号的计算和存储 PF。拟新增可选 `rdma_if_names`，空列表不渲染 `ifNames`，保持旧行为。共享插件使用 `deviceIDs`，SR-IOV 插件使用 `devices`，不可互换。启用 IPvlan 前要求有效计算口白名单且不含存储口。单份 ConfigMap 会影响整个 DS 的节点，不可在网络入口悄悄改它；由原管理者独立审核、滚动更新并核验实际设备访问。不同节点接口命名不一致时不能盲目合并名单。

## 2. 参数约定

以下为拟议默认值，统一放 `inventory/group_vars/all/defaults.yaml`，站点配置仅在 `env.yaml.example` 添加注释示例，绝不写入用户的实际 env.yaml。版本不带 v，由物料模板负责拼接。沿用已有 `is_offline`、`offline_artifacts`、`registry` 和 Helm 安装逻辑。

```yaml
network_operator_enabled: false
network_operator_version: "26.10.1"
network_operator_namespace: nvidia-network-operator
network_operator_registry: "{{ registry }}"
roce_network_mode: ipvlan           # ipvlan / hostdev / both
roce_multus_owner: operator         # operator / existing
roce_whereabouts_version: "0.9.4"
roce_network_namespace: default
roce_mtu: 4500
roce_rails: []                      # 每条轨显式声明，空列表禁止部署
roce_vf_management: existing        # existing / managed
roce_vfs_per_pf: 1                  # 首版只支持每 PF 一个 VF
roce_vf_resource: nvidia.com/hostdev
roce_vf_device_ids: []              # 站点确认，例如 ["101e"]
rdma_if_names: []                   # 现有共享插件可选白名单
```

默认关闭时，即使显式调用也应在访问宿主机、拉取镜像和修改集群前结束；关闭不是卸载。启用后默认只读 plan。写入还需本次调用显式指定 `-e roce_action=apply`。`roce_action` 不落入永久配置。配置错拼、空值、未知枚举一律报错，不回退成全节点部署。

站点示例（仅展示两条轨的数据结构，不是八轨配置）：

```yaml
network_operator_enabled: true
roce_network_mode: both
roce_vf_device_ids: ["101e"]
roce_rails:
  - {id: 0, pf: ens108np0, subnet: 192.168.3.0/24, start: 192.168.3.101, end: 192.168.3.110}
  - {id: 1, pf: ens109np0, subnet: 192.168.4.0/24, start: 192.168.4.101, end: 192.168.4.110}
rdma_device_ids: ["1021"]
rdma_if_names: [ens108np0, ens109np0]
```

- 用专用 inventory 组 `roce_nodes` 指定授权节点；首台 `k8s_master` 做 API 操作。核对 inventory 与 K8s Node 一一对应。空组、名称歧义或 `--limit` 排除管理节点时禁止写入。首批通过组成员明确圈定，不用 `rdma=true` 或 NFD 标签批量选取。已标记但本次不在范围的节点仍要计入集群对象影响面。
- 独立标签 `roce-network=enabled` 控制 Operator 管理的 DS 和新装 Whereabouts，不沿用测试用 `hostdev-test`。旧策略已存在时只报告差异，不直接替换标签或 affinity。NFD 和 Operator 自身的调度作用域另行审核。
- id 从 0 开始连续且唯一；生成 `roce-ipvlan-<id>`、`roce-vf-<id>` 与 `net<id+1>`。检测重复接口、地址越界、网络/广播地址、区间逆序、子网重叠与宿主机、Pod、Service、存储路由冲突。两个模式共享每轨地址池，按同时申请该轨的 Pod 总数加滚动余量核算；样例每轨 10 个地址，不能用于 128 个 Worker。
- 节点发现 PF PCI、接口、HCA、固件 VF 上限和 virtfn0，不从网卡名猜 PCI。验证不是 VF、bond 成员、存储或管理接口，链路和 MTU 满足要求。首版要求同名 PF 对应同轨，VF 模式还要求 PF PCI 列表在选中节点一致；异构时停止，不能取 BDF 并集，否则可能选中另一节点存储卡。HCA 名称以实测映射生成验收参数，不硬编码 `mlx5_00`。
- `existing` Multus 模式不下发第二套 Multus 或插件安装 DS，逐节点检查目标 CNI 二进制与默认委托。预装 NFD 则关闭 chart 内重复安装。已有 NicClusterPolicy 只允许校验或更新本入口可证明拥有的字段；不能覆盖已有策略的驱动、亲和性和其他组件配置。

## 3. 入口与执行顺序

拟新增目录（尚未创建）：

```text
playbook/network-operator.yaml
playbook/roles/network-operator/
  tasks/{main,discover,plan,artifacts,operator,policy,whereabouts,networks,verify}.yaml
  templates/{values,nic-cluster-policy,whereabouts,ipvlan-nad,hostdevice-network}.yaml.j2
playbook/roles/roce-node/
  tasks/{main,preflight,backup,vf,verify}.yaml
  templates/{roce-vfs.sh,roce-vfs.service}.j2
scripts/offline/download-network-operator-offline.sh
```

| 阶段 | 执行位置 | 写入条件与验收 |
|---|---|---|
| 1. 发现 | 首 master + 所有目标节点 | 只读查版本、插件所有者、镜像路径、Pod 分配、GPU 进程、业务 QP、网络及 PCI 基线。任何节点失败则整批停止 |
| 2. 计划 | 首 master 汇总 hostvars | 输出影响节点、资源名、每轨 PF→VF→网段表、冲突及物料缺失。plan 到此结束。每次 apply 重新检查，不能依赖上次结果 |
| 3. 准备 | 控制机 + 首 master | 校验完整物料再同步，渲染并审核 Helm 与 CR。新 CRD 先安装并等待 Established，再执行相应 CR 的 server dry-run。没有集群级变更授权则不更新影响已上线节点的策略 |
| 4. 节点 | `serial: 1`，失败即停 | 按节点保存受限备份，复查占用。managed 模式仅在批准的维护窗口创建缺失 VF，先单轨验 PF，再处理其他轨；只改空闲 VF 的 MTU，绝不清零重建。备份后才打标签 |
| 5. 验证 | 每节点完成后由首 master 检查 | 标签触发 DS，下发前确保对象选择器不命中未备份节点。检查插件就绪、Calico 默认网络、DNS/API、目标资源与物理网络基线。任一失败停止下一节点 |
| 6. 发布 | 首 master | 创建选中模式的网络定义；校验 HostDeviceNetwork ready、NAD 注解和 IPAM。生成任务验收说明，不自动申请 GPU |

每次运行都执行前置保护，不能用标签跳过检查。集群级对象在独立的首 master play 中执行，不能在 serial 批次中依靠 run_once 保证全局一次。对于已上线节点，忽略本入口自己的既有对象差异以外的无关字段；检查到正在使用的 VF 不读写其 MTU，不把已移入 Pod 的网口判成缺失。无变化重跑不重新标记、重启或重装，备份只在实际写入前保存。

VF 持久化拟采用 systemd oneshot，等待驱动与指定 PF 就绪，逐个验证 PCI、驱动、VF 数量及 MTU；不得重启网络服务。启动时序需实机验证，未验证前默认 `existing` 且不安装服务。禁止自动卸载、强制回滚或删除 IPPool。失败时保留已完成轨列表、变更前后摘要和本地备份路径，按[手工回退边界](02-Network-Operator离线部署手册.md)处理。

## 4. 离线物料

版本由 `scripts/offline/versions.env.j2` 从同一组默认值导出，保持已有生成入口。拟按下列布局放在控制机，不将大包纳入 Git：

```text
offline/artifacts/network-operator/v26.10.1/
  charts/network-operator-26.10.1.tgz
  images/<amd64|arm64>/<镜像名>-<标签>.tar.gz
  image-map.json
  SHA256SUMS
offline/artifacts/whereabouts/v0.9.4/
  manifests/<两个 CRD、DaemonSet、reconciler 原版文件>
  images/<amd64|arm64>/whereabouts-v0.9.4.tar.gz
  image-map.json
  SHA256SUMS
```

- image-map 逐项记录源引用、目标仓库相对路径、平台、源 digest、归档路径。覆盖 chart 依赖、init 容器、NFD、Multus、plugins、SR-IOV 插件及 Whereabouts，按启用模式裁剪。独立共享插件仍沿用 device-plugin 物料；MPI Operator、NGC、NCCL、NFS 不作为部署依赖。
- 复用 `playbook/tasks/sync-offline-image.yml` 的 `_img_src/<架构>/_img_tar` 约定，按 `_img_dst` 明确路径，使用返回的 `_img_archs` 与实际调度架构交叉检查。不能从 amd64 推断 arm64 可用。版本化存放，缺包或校验失败时禁止向公网回退。在线路径不调用该任务。
- Harbor 默认复用 `registry`，现场 nvidia 项目由站点覆盖 `network_operator_registry`，不修改全局 `harbor_project`。验证目标项目和 CA，核查渲染结果及实际 Pod 镜像，不只检查 Helm 主镜像。多架构索引不完整时先查源仓库各平台，再同步，不能把单平台推送标为完整多架构。

## 5. 实现与验收顺序

1. 先实现默认关闭、只读发现与冲突报告。离线构造空组、混合管理、旧 Multus、同型号存储 PF、异构 BDF、地址不足样例。验证失败路径零写入。
2. 实现物料脚本、渲染及共享插件可选白名单。比对原有站点未设置新变量时的清单，检查 env 示例键与实际加载变量一致。验证两种单模式、both、已有资源冲突和重复执行。
3. 有维护窗口后单节点灰度。新建普通 Pod 查默认网络，再检查每轨 RoCE v2 GID、计算 HCA 可用且存储 verbs 不可访问、VF 回收与重启恢复。逐台扩展，单机失败不得继续。核对 CNI 插件校验值，覆盖 Calico 重启场景。
4. 按 [MPIJob 手册](03-MPIJob与NCCL性能测试手册.md)重跑四机，记录正确性、版本、通道、带宽、异常和地址回收。历史 370 GB/s 仅为本次硬件对照，不设为通用交付门槛。多 Pod 并发、混合负载、异常回收与 128 节点规模另行验证。

本阶段不纳入 Macvlan、SR-IOV CNI、NV-IPAM、PF 直通、SR-IOV Network Operator，也不自动迁移存量共享插件。需要实机验证的项目不能以静态检查代替。
