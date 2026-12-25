# Network Operator 离线部署手册

[方案选型](01-技术架构与网络方案选型.md) · [任务验证](03-MPIJob与NCCL性能测试手册.md)

本文按实测配置重整，示例不是现场原始文件。适用于已部署 Calico、GPU Device Plugin、宿主机 NVIDIA 驱动和 OFED 的集群。现场已有同名策略时只比较差异，不要直接覆盖。涉及 CNI 或 SR-IOV 的写操作须有变更窗口、带外管理及回退条件，逐节点执行。

## 1. 离线材料与镜像

| 材料 | 验证版本或要求 |
|---|---|
| NVIDIA Network Operator Helm chart | 26.10.1，要求 Kubernetes ≥ 1.32，实测 1.35.8 |
| Operator | nvidia/network-operator:v26.10.1 |
| 初始化容器 | nvidia/network-operator-init-container:network-operator-v26.10.1 |
| 策略组件 | nvidia/mellanox 下的 multus-cni、plugins、sriov-network-device-plugin，标签 network-operator-v26.10.1 |
| NFD、共享 RDMA 插件 | 按 Helm 渲染结果和现有 DS/节点策略核实，避免重复部署 |
| Whereabouts | nvidia/k8snetworkplumbingwg/whereabouts:v0.9.4，配套同版本两个 CRD、DS、reconciler |

表中镜像以现场 Harbor 为前缀，非完整镜像锁定清单。联网端准备好含依赖的 chart、镜像及校验值，离线端确认各节点可拉取、架构匹配、CA 可信。下文用 `harbor.local.clusters` 示意。Helm 不会渲染后续由策略动态创建的全部镜像。

```bash
helm template network-operator ./network-operator -n nvidia-network-operator \
  -f values-offline.yaml > rendered.yaml
grep -nE 'image:|repository:|INIT_CONTAINER' rendered.yaml
kubectl get ds -A | grep -Ei 'multus|whereabouts|sriov|rdma|nfd|feature-discovery'
kubectl get nodes -L hostdev-test,rdma,rdma-operator
```

values-offline.yaml 由现场按 chart 默认值准备，核对 Operator、init container 和 NFD 引用。首次安装且确认没有冲突时执行：

```bash
helm install network-operator ./network-operator -n nvidia-network-operator \
  --create-namespace -f values-offline.yaml --wait
kubectl get pods -n nvidia-network-operator
kubectl get nicclusterpolicy
kubectl get nicnodepolicy
```

## 2. 目标节点备份与边界

先核对节点 GPU/RDMA 分配、宿主机计算进程、活动 QP、现有默认 CNI、库存 IP 和路由。确认没有其他任务使用目标设备。下例在每台目标宿主机以 root 执行，备份包含认证文件，只留本机。

```bash
(
  set -eu
  umask 077
  d=$(mktemp -d /root/roce-backup.XXXXXXXX)
  echo "$d"
  cp -a /etc/cni/net.d /opt/cni/bin "$d/"
  sha256sum /opt/cni/bin/* > "$d/cni.sha256"
  ip -br addr > "$d/addr"
  ip -4 route show table all > "$d/routes"
  rdma link show > "$d/rdma"
  for i in {108..115}; do
    dev=ens${i}np0
    ip -d link show "$dev" > "$d/$dev.link"
    cat /sys/class/net/$dev/device/sriov_numvfs > "$d/$dev.numvfs"
    readlink -f /sys/class/net/$dev/device
  done
)
```

现场计算接口 ens108np0～ens115np0，MTU 4500，PF 为 15b3:1021；PCI 总线依次 19、29、3b、5c、9b、aa、bb、da。**排除存储 bond0 及 53:00.0/.1、业务 56:00.0/.1**。不同机型按实际拓扑重建白名单。先确认 `hostdev-test=true` 未覆盖非测试节点。

## 3. VF 模式专用：逐 PF 创建

仅使用 IPvlan 时跳过。实测使用内核 mlx5_core、legacy eSwitch，不使用 VFIO。首次启用 SR-IOV 可能引起 PF 瞬时波动。每张 PF 仅创建 1 个 VF；已有 VF 的端口不得清零重建。确认 SR-IOV 固件已启用、totalvfs ≥ 1、自动绑定驱动开启、PF UP 且 RDMA ACTIVE。以下为首口示例，**不是无人值守批量脚本**。

```bash
(
  set -eu
  pf=ens108np0
  p=/sys/class/net/$pf/device
  test "$(basename "$(readlink -f "$p")")" = 0000:19:00.0
  test "$(cat "$p/sriov_numvfs")" = 0
  test "$(cat "$p/sriov_drivers_autoprobe")" = 1
  echo 1 > "$p/sriov_numvfs"
  udevadm settle
  test "$(cat "$p/virtfn0/device")" = 0x101e
  test "$(basename "$(readlink -f "$p/virtfn0/driver")")" = mlx5_core
  vf=$(ls "$p/virtfn0/net")
  test -n "$vf"
  test -n "$(ls "$p/virtfn0/infiniband")"
  flags=$(cat "/sys/class/net/$vf/flags")
  (( (flags & 1) == 0 )) || exit 1
  ip link set dev "$vf" mtu 4500
  ip -br link show "$vf"
  ip -4 addr show dev "$pf"
  ip -4 route show dev "$pf"
  rdma link show
)
```

与备份核对 PF 地址、路由、链路及存储状态后，才逐轨替换接口及预期 PCI。失败后可能已有 VF，先检查现场，不自动回滚。VF 接入前 DOWN、GUID 全零在本次环境中未阻塞通信；接入后验证 PORT_ACTIVE、RDMA MTU 4096。创建与 MTU 设置未做重启持久化。

## 4. 设备插件与 Multus

共享插件保留既有管理方式：node221 由 NicNodePolicy 管理，其余三台由原 rdma-shared-dp-ds 管理。不要让两个插件在同一节点注册同名资源。已验证共享选择器为 `vendors: ["15b3"]`、`deviceIDs: ["1021"]`，资源 `rdma/hca_shared_devices`，逻辑配额 1000。此选择器也覆盖存储 PF，生产前增加 `ifNames` 计算接口白名单并回归。注意下方 SR-IOV 选择器字段是 `devices`。

双模式策略示例，保存为 policy.yaml。仅 IPvlan 且无现有 VF 业务时，新装可省略 sriovDevicePlugin 段。不要重新应用早期按 pciAddresses 选择 PF 的旧文件。

```yaml
apiVersion: mellanox.com/v1alpha1
kind: NicClusterPolicy
metadata:
  name: nic-cluster-policy
spec:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: hostdev-test
              operator: In
              values: ["true"]
  secondaryNetwork:
    multus:
      repository: harbor.local.clusters/nvidia/mellanox
      image: multus-cni
      version: network-operator-v26.10.1
      deploymentType: thin
    cniPlugins:
      repository: harbor.local.clusters/nvidia/mellanox
      image: plugins
      version: network-operator-v26.10.1
  sriovDevicePlugin:
    repository: harbor.local.clusters/nvidia/mellanox
    image: sriov-network-device-plugin
    version: network-operator-v26.10.1
    config: |
      {"resourceList":[{"resourcePrefix":"nvidia.com","resourceName":"hostdev","selectors":{
        "vendors":["15b3"],"devices":["101e"],"drivers":["mlx5_core"],"isRdma":true,
        "rootDevices":["0000:19:00.0","0000:29:00.0","0000:3b:00.0","0000:5c:00.0",
          "0000:9b:00.0","0000:aa:00.0","0000:bb:00.0","0000:da:00.0"]}}]}
```

## 5. 独立部署 Whereabouts

本版本 secondaryNetwork 不提供旧 ipamPlugin 字段。在四个 v0.9.4 上游文件所在目录保存 kustomization.yaml：

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - whereabouts.cni.cncf.io_ippools.yaml
  - whereabouts.cni.cncf.io_overlappingrangeipreservations.yaml
  - daemonset-install.yaml
  - reconciler-deployment.yaml
images:
  - name: ghcr.io/k8snetworkplumbingwg/whereabouts
    newName: harbor.local.clusters/nvidia/k8snetworkplumbingwg/whereabouts
    newTag: v0.9.4
patches:
  - target:
      kind: DaemonSet
      name: whereabouts
    patch: |-
      - op: add
        path: /spec/template/spec/nodeSelector
        value: {hostdev-test: "true", kubernetes.io/os: linux}
  - target:
      kind: Deployment
      name: whereabouts-reconciler
    patch: |-
      - op: add
        path: /spec/replicas
        value: 1
      - op: add
        path: /spec/template/spec/nodeSelector
        value: {hostdev-test: "true", kubernetes.io/os: linux}
      - op: add
        path: /spec/template/spec/tolerations
        value: [{operator: Exists, effect: NoSchedule}]
```

先 `kubectl kustomize .` 核实镜像、选择器和容忍条件；示例替换对应字段，已有站点约束须合并。首次部署先对策略做 `kubectl apply --dry-run=server -f policy.yaml`，审核后 `kubectl apply -f policy.yaml`，在 Whereabouts 目录执行 `kubectl apply -k .`。无目标节点时控制器可能暂未就绪。仅给已备份的首台测试机添加标签，例如 `kubectl label node node221 hostdev-test=true`。

检查 DS 就绪、reconciler 单副本、host-device/ipvlan/whereabouts 二进制及 whereabouts.d 下 kubeconfig 存在性和权限。核实 00-multus.conflist 委托 Calico 且 nodename 正确。实测 host-local、loopback、portmap、tuning 被替换；Calico 配置变化后需重新核对 Multus 委托。先新建普通 Pod 验证默认 IP、DNS、API 443，再逐台扩展。VF 模式每节点期望 allocatable 为 8，另查已申请量，不能把 allocatable 当剩余量。

## 6. 生成八轨网络对象

在管理机的空目录执行，按需选一种或两种。以下 CIDR 是测试值，先排除路由冲突；两个模式共用同一批池，每轨仅 10 个 IP，不适用于 128 节点。仅创建网络对象不会移动接口。

```bash
(
  set -euo pipefail
  set -C
  for mode in ipvlan vf; do
    for i in {0..7}; do
      jq -n --arg m "$mode" --argjson i "$i" '
        ("roce-"+$m+"-"+($i|tostring)) as $name |
        ("192.168."+(($i+3)|tostring)+".") as $p |
        {type:"whereabouts",datastore:"kubernetes",
         kubernetes:{kubeconfig:"/etc/cni/net.d/whereabouts.d/whereabouts.kubeconfig"},
         range:($p+"0/24"),range_start:($p+"101"),range_end:($p+"110")} as $ipam |
        if $m=="ipvlan" then
          {apiVersion:"k8s.cni.cncf.io/v1",kind:"NetworkAttachmentDefinition",
           metadata:{name:$name,namespace:"default"},
           spec:{config:({cniVersion:"0.3.1",name:$name,type:"ipvlan",mode:"l2",mtu:4500,
             master:("ens"+(($i+108)|tostring)+"np0"),ipam:$ipam}|tojson)}}
        else
          {apiVersion:"mellanox.com/v1alpha1",kind:"HostDeviceNetwork",metadata:{name:$name},
           spec:{networkNamespace:"default",resourceName:"nvidia.com/hostdev",ipam:($ipam|tojson)}}
        end' > "roce-$mode-$i.json"
    done
  done
)
```

分别对所选文件做服务端 dry-run、审核后 apply。VF 的 NAD 由 Operator 生成，核对 resourceName 注解；不要另行创建同名 NAD。启动 [MPIJob](03-MPIJob与NCCL性能测试手册.md) 后核对每轨地址与设备，删除测试任务后核对池分配和重叠地址预留回到基线。

## 7. 停止及回退边界

异常时停止扩展。先保存任务日志并在插件仍运行时正常删除本次测试任务，等待 CNI DEL 回收。确认没有其他使用者后才撤销新增网络对象、测试标签和组件变更。移除标签不等于恢复主机 CNI 文件；停掉对应写入方后对比备份，按变更清单恢复，保留当前有效认证文件，不整目录覆盖。只有原值为 0 且确认 VF 空闲、已撤销调度并获维护授权，才考虑逐 PF 恢复 VF 数量。最后复核默认 Pod 网络、PF IP、路由、RDMA 和存储。不要批量删除共享 CRD 或直接清空地址池。
