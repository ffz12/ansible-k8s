#!/bin/bash
# k8s-check.sh —— 集群只读巡检: 在第一台 master 上执行 kubectl / etcdctl / kubeadm 汇总状态。
# 用法: bash scripts/k8s-check.sh
# 不会改任何东西; 需要控制机上有 ansible 和 inventory/hosts。

case "${1:-}" in -h|--help|help) sed -n '2,4p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;; esac

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="$REPO/inventory/hosts"
[ -f "$INV" ] || { echo "k8s-check: 找不到 $INV; 先 bash init.sh 生成并编辑 inventory/hosts" >&2; exit 1; }
command -v ansible >/dev/null 2>&1 || { echo "k8s-check: 找不到 ansible" >&2; exit 1; }

remote=$(cat <<'EOS'
export KUBECONFIG="${KUBECONFIG:-/etc/kubernetes/admin.conf}"
echo "=== 节点 ==="
kubectl get nodes -o wide
echo; echo "=== 非 Running 的 Pod ==="
kubectl get pod -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed"' || true
echo; echo "=== 待审批 CSR ==="
kubectl get csr 2>/dev/null | awk 'NR==1 || /Pending/' || true
echo; echo "=== /readyz ==="
kubectl get --raw /readyz 2>&1; echo
echo; echo "=== etcd ==="
if [ -f /etc/profile.d/etcdctl.sh ]; then
  . /etc/profile.d/etcdctl.sh
  etcdctl endpoint health -w table 2>&1 || true
else
  echo "(本机没有 /etc/profile.d/etcdctl.sh, 跳过)"
fi
echo; echo "=== 证书到期(第一台 master) ==="
kubeadm certs check-expiration 2>/dev/null | grep -vE '^\[check-expiration\]|^W[0-9]' || true
echo; echo "=== GPU / RDMA 资源 ==="
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\tGPU="}{.status.capacity.nvidia\.com/gpu}{"\tRDMA="}{.status.capacity.rdma/hca_shared_devices}{"\n"}{end}' 2>/dev/null; echo
echo; echo "=== 非 Bound 的 PVC / Released 的 PV ==="
kubectl get pvc -A --no-headers 2>/dev/null | awk '$3 != "Bound"' || true
kubectl get pv --no-headers 2>/dev/null | awk '$5 == "Released"' || true
echo; echo "=== 结束 ==="
EOS
)
ansible -i "$INV" 'k8s_master[0]' -m shell -a "$remote"
