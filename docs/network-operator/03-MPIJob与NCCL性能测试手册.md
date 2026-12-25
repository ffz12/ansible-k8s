# MPIJob 与 NCCL 性能测试手册

[网络部署](02-Network-Operator离线部署手册.md) · [结果与口径](04-四机32卡H100网络性能验证报告.md)

复现目标：4 Worker × 8 H100，1 个不参与计算的 Launcher。以下为基于现场配置整理的调试模板，不自动运行训练。只在平台批准的命名空间和调度路径执行。先确认已有 MPIJob v2beta1 控制器，不重复安装；若平台要求统一提交任务，通过平台申请，不能以替换控制器代替审批。

## 1. 前置检查

- 确认四台测试节点空闲，标签 `hostdev-test=true` 仅指向预期机器；裸机、VF、IPvlan 依次执行，不能同时占用同一批 GPU。
- 核对 Launcher 和 Worker 候选节点的 /mnt/nfs 是同一可信 NFS 导出，`hostPath: Directory` 只验证目录存在。镜像带 HPC-X OpenMPI 4.1.7rc1、sshd，现场监听 3217。每台 Worker 应有独立 SSH 主机密钥；不要将私钥制作进镜像或写入日志。
- 使用 NFS 上支持 MPI 的 nccl-tests 和 NCCL 2.29.7。容器自带测试程序未发现 MPI 链接，不能以 `mpirun hostname` 成功代替跨节点集合通信验证。

## 2. IPvlan 调试模板

保存为 nccl-ipvlan.yaml。示例将共用字段用 YAML 锚点展开，Worker 单独申请 GPU。启动前核对镜像中 `sshd -T` 的端口、主机密钥位置及认证策略。测试仅使用受控镜像与可信工作负载，检查 Operator 挂载的原始 Secret 权限；复制为 0600 不会改变原挂载权限。

```yaml
apiVersion: kubeflow.org/v2beta1
kind: MPIJob
metadata:
  name: nccl-ipvlan
  namespace: default
spec:
  slotsPerWorker: 8
  sshAuthMountPath: /etc/mpi-ssh
  runPolicy:
    cleanPodPolicy: Running
  mpiReplicaSpecs:
    Launcher:
      replicas: 1
      restartPolicy: Never
      template:
        spec:
          nodeSelector: &nodes {hostdev-test: "true"}
          volumes: &volumes
            - name: nfs
              hostPath: {path: /mnt/nfs, type: Directory}
            - name: shm
              emptyDir: {medium: Memory, sizeLimit: 32Gi}
          containers:
            - name: launcher
              image: &image harbor.local.clusters/kubernetes/ngc:25.06-py3-ssh
              imagePullPolicy: IfNotPresent
              volumeMounts: &mounts
                - {name: nfs, mountPath: /mnt/nfs, readOnly: true}
                - {name: shm, mountPath: /dev/shm}
              env:
                - {name: NVIDIA_VISIBLE_DEVICES, value: "void"}
                - {name: NCCL_HOME, value: /mnt/nfs/nccl-2.29.7-1/build}
                - {name: NCCL_IB_HCA, value: "=mlx5_00:1,mlx5_01:1,mlx5_02:1,mlx5_03:1,mlx5_04:1,mlx5_05:1,mlx5_06:1,mlx5_07:1"}
              command:
                - /bin/bash
                - -ec
                - |
                  umask 077
                  install -d -m 700 /root/.ssh
                  install -m 600 /etc/mpi-ssh/id_rsa /root/.ssh/mpi_id_rsa
                  cat > /root/.ssh/config <<'EOF'
                  Host nccl-ipvlan-worker-*
                      Port 3217
                      User root
                      IdentityFile /root/.ssh/mpi_id_rsa
                      IdentitiesOnly yes
                      BatchMode yes
                      StrictHostKeyChecking yes
                      UserKnownHostsFile /root/.ssh/known_hosts
                  EOF
                  chmod 600 /root/.ssh/config
                  exec sleep inf
    Worker:
      replicas: 4
      restartPolicy: Never
      template:
        metadata:
          annotations:
            k8s.v1.cni.cncf.io/networks: |
              [
                {"name":"roce-ipvlan-0","interface":"net1"},
                {"name":"roce-ipvlan-1","interface":"net2"},
                {"name":"roce-ipvlan-2","interface":"net3"},
                {"name":"roce-ipvlan-3","interface":"net4"},
                {"name":"roce-ipvlan-4","interface":"net5"},
                {"name":"roce-ipvlan-5","interface":"net6"},
                {"name":"roce-ipvlan-6","interface":"net7"},
                {"name":"roce-ipvlan-7","interface":"net8"}
              ]
        spec:
          nodeSelector: *nodes
          volumes: *volumes
          containers:
            - name: worker
              image: *image
              imagePullPolicy: IfNotPresent
              volumeMounts: *mounts
              resources:
                requests: {nvidia.com/gpu: 8, rdma/hca_shared_devices: 1}
                limits: {nvidia.com/gpu: 8, rdma/hca_shared_devices: 1}
              command:
                - /bin/bash
                - -ec
                - |
                  umask 077
                  install -d -m 700 /root/.ssh
                  install -d -m 755 /run/sshd
                  install -m 600 /etc/mpi-ssh/authorized_keys /root/.ssh/authorized_keys
                  /usr/sbin/sshd -t
                  /etc/init.d/ssh restart
                  exec sleep inf
```

与现场的区别：调试模板不在 Launcher 启动入站 sshd，NCCL 参数由 Launcher 通过 `mpirun -x` 统一传递。若调度平台需要额外环境变量或标签，提交前补齐。VF 版另存为 nccl-vf.yaml，逐项替换：

| IPvlan | VF |
|---|---|
| 所有 `nccl-ipvlan`（含 SSH Host 模式） | `nccl-vf` |
| `roce-ipvlan-0`～`roce-ipvlan-7` | `roce-vf-0`～`roce-vf-7` |
| requests、limits 的 `rdma/hca_shared_devices: 1` | `nvidia.com/hostdev: 8` |
| Launcher 的 NCCL_IB_HCA | `=mlx5_0:1,mlx5_1:1,mlx5_2:1,mlx5_3:1,mlx5_4:1,mlx5_5:1,mlx5_6:1,mlx5_7:1` |

## 3. 提交与检查（管理机）

```bash
JOB=nccl-ipvlan  # VF 轮改为 nccl-vf
kubectl apply --dry-run=server -f "$JOB.yaml" && kubectl apply -f "$JOB.yaml"
kubectl get pods -n default -o wide
```

等 5 个 Pod 就绪，在同一终端核对 Worker 分布、网络及八张 GPU：

```bash
for i in {0..3}; do
  p="$JOB-worker-$i"
  kubectl get pod -n default "$p" -o json | jq -r '
    .spec.nodeName, (.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] | fromjson[] |
    [.interface, (.ips|join(",")), (."device-info".pci."pci-address" // "-"),
     (."device-info".pci."rdma-device" // "-")] | @tsv)'
  kubectl exec -n default "$p" -- bash -c 'nvidia-smi -L; ibv_devices; df -hT /mnt/nfs /dev/shm; ulimit -l'
done
```

net1～net8 分别对应 192.168.3～10 网段。VF 逐轨按实际 virtfn0 的 PCI 与 RDMA 名核对，不能假定资源池按轨排序。IPvlan 对照 `/sys/class/infiniband/<HCA>/ports/1/gid_attrs/{ndevs,types}/<索引>` 与 `gids/<索引>`，确认接口、RoCE v2 及 IPv4 映射地址与 Pod 一致。忽略其他命名空间不可读的条目。错轨时停止，不以性能测试代替映射验证。

### 初始化 SSH 主机信任

仅在确认当前任务和 Worker 身份后，从 Kubernetes 受信通道读取主机公钥。检查各 Worker 指纹，不要盲目信任变更。示例使用现场 default 命名空间及 hostfile 短域名；若 hostfile 使用完整域名则同步修改。Launcher 重建或 Worker 主机密钥更新后重新核验。

```bash
LAUNCHER=$(kubectl get pods -n default --field-selector=status.phase=Running -o name | grep "^pod/$JOB-launcher-")
(
  set -euo pipefail
  test -n "$LAUNCHER"
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' EXIT
  for i in {0..3}; do
    p="$JOB-worker-$i"
    key=$(kubectl exec -n default "$p" -- cat /etc/ssh/ssh_host_ed25519_key.pub)
    [[ $key == ssh-ed25519\ * ]]
    printf '[%s.%s.default.svc]:3217 %s\n' "$p" "$JOB" "$key" >> "$tmp"
  done
  test "$(wc -l < "$tmp")" -eq 4
  ssh-keygen -lf "$tmp"
  test "$(awk '{print $3}' "$tmp" | sort -u | wc -l)" -eq 4 || { echo '主机公钥重复，检查镜像'; exit 1; }
  kubectl exec -i -n default "$LAUNCHER" -- bash -ec '
    umask 077
    f=$(mktemp /root/.ssh/mpi-hosts.XXXXXXXX)
    cat > "$f"
    test "$(wc -l < "$f")" -eq 4
    mv "$f" /root/.ssh/known_hosts
  ' < "$tmp"
)
```

上一步成功后进入 Launcher：`kubectl exec -it -n default "$LAUNCHER" -- bash --norc`。现场交互式 bash 的 .bashrc 会重启 SSH，故跳过。`cat /etc/mpi/hostfile` 应仅列出四个 Worker，各有 slots=8。

## 4. 四机 32 卡测试（Launcher 内 Bash）

```bash
set -o pipefail
export LD_LIBRARY_PATH="$NCCL_HOME/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export NCCL_IB_ECE_ENABLE=0 NCCL_NVLS_ENABLE=2 NCCL_CROSS_NIC=0
export NCCL_NET=IB NCCL_IB_DISABLE=0 NCCL_SOCKET_IFNAME='=eth0'
export NCCL_IB_ADDR_FAMILY=AF_INET NCCL_IB_ADDR_RANGE=192.168.0.0/16 NCCL_IB_ROCE_VERSION_NUM=2
export NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,NET OMP_NUM_THREADS=1
unset NCCL_IB_GID_INDEX NCCL_ALGO NCCL_PROTO NCCL_NET_GDR_LEVEL
BIN=/mnt/nfs/nccl-tests-master/build/all_reduce_perf
MPI=(mpirun --allow-run-as-root --hostfile /etc/mpi/hostfile --bind-to none
  --mca plm_rsh_args '-p 3217' --mca pml ob1 --mca btl self,vader,tcp
  --mca coll '^ucc,hcoll' --mca btl_tcp_if_include eth0 --mca oob_tcp_if_include eth0
  -x PATH -x LD_LIBRARY_PATH -x NCCL_NET -x NCCL_IB_DISABLE -x NCCL_IB_ECE_ENABLE
  -x NCCL_IB_HCA -x NCCL_SOCKET_IFNAME -x NCCL_IB_ADDR_FAMILY -x NCCL_IB_ADDR_RANGE
  -x NCCL_IB_ROCE_VERSION_NUM -x NCCL_CROSS_NIC -x NCCL_NVLS_ENABLE -x NCCL_DEBUG
  -x NCCL_DEBUG_SUBSYS -x OMP_NUM_THREADS)
"${MPI[@]}" -np 4 --map-by ppr:1:node --tag-output ldd "$BIN" | grep -E 'libnccl|libmpi|not found'
"${MPI[@]}" -np 32 --map-by ppr:8:node hostname | sort | uniq -c
```

确认四台均加载 NFS 的 libnccl.so.2、MPI 库无缺失、每台启动 8 进程，再测试。用 `-f 2` 固定 8 GiB 单次正常退出。现场持续测试改用 `-f 0 -i 0`，该构建会反复输出同一大小；人工停止后只能统计完整行，不能报告正常退出。

```bash
LOG=$(mktemp /tmp/nccl-8G.XXXXXXXX.log)
"${MPI[@]}" -np 32 --map-by ppr:8:node "$BIN" \
  -b 8G -e 8G -f 2 -g 1 -w 5 -n 20 -c 1 2>&1 | tee "$LOG"
rc=$?
printf 'rc=%s log=%s\n' "$rc" "$LOG"
grep -E 'NCCL version|Out of bounds|Avg bus bandwidth|NCCL WARN|UCX ERROR|via NET/Socket' "$LOG"
grep 'ncclIbConnect: NCCL Dev' "$LOG" | grep -oE 'GID [0-9]+' | sort | uniq -c
for i in {0..3}; do
  echo "Worker $i"
  grep "worker-$i:" "$LOG" | grep -oE 'NET/IB/[0-9]+/GDRDMA' | sort | uniq -c
done
```

统计当前构建的 FP32 SUM 完整行；若列格式不同，先看表头再调整。`#wrong` 非零判失败，异常中止另行报告。

```bash
awk '$1==8589934592 && $3=="float" && $4=="sum" && NF==13 &&
     $8~/^[0-9]+[.][0-9]+$/ && $12~/^[0-9]+[.][0-9]+$/ &&
     $9~/^[0-9]+$/ && $13~/^[0-9]+$/ {
       n++; a+=$8; b+=$12; err+=$9+$13
     } END {
       if(!n) exit 1
       printf "rows=%d out=%.2f in=%.2f avg=%.2f GB/s wrong=%d\n",n,a/n,b/n,(a+b)/(2*n),err
       if(err) exit 2
     }' "$LOG"
```

裸机对照在宿主机独立运行：系统 MPI、四节点 hostfile、bond0 控制通信、双零 PF HCA、10.10.0.0/16、移除 Pod SSH 端口参数。保持消息大小、预热和迭代一致。不要把裸机与 Pod 任务同时跑在同一批 GPU 上。

## 5. 故障记录与收尾

| 现象 | 实测处理 |
|---|---|
| `bad ownership or modes for directory /root/.ssh` | Secret 挂载目录 1777。改挂 /etc/mpi-ssh，本地 .ssh 0700、授权文件 0600，保留 StrictModes |
| `UNPROTECTED PRIVATE KEY FILE` | Launcher 身份文件实际为 0644，使用本地受限文件；生产另审原始挂载权限 |
| `Host key verification failed` | 空 known_hosts 或端口不匹配，按 `[主机]:3217` 核对，不关闭主机校验 |
| `undefined symbol: ncclTeamLsa` | 容器默认库不匹配。使用 NFS 的 2.29.7，传递 LD_LIBRARY_PATH，以各 Rank 初始化日志为准 |
| `remote lane 0 is used more than once` | MPI_Comm_split 调入 UCC/UCX。排除 ucc,hcoll 后通过；MPI 使用 TCP，不表示 NCCL GPU 数据走 TCP |
| 只看到 Connected all rings | 不能认定完成；检查 GPU、RDMA 流量与重传增量。裸机调整多项参数后恢复，未确定单一根因 |

退出 Launcher 前记录日志路径。管理机用 `kubectl exec -n default "$LAUNCHER" -- cat <实际日志路径>` 将输出保存至新文件并核验。模板使用 sleep，停止 mpirun 不释放资源。确认测试结束和日志已保存，再删除对应 MPIJob，检查旧 Pod 退出、GPU/VF 申请归零、地址池及重叠预留回到基线，然后才能切换方案。
