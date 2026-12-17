#!/bin/bash
# k8sctl.sh —— ansible-k8s 薄封装: 自动带 -i inventory/hosts 直接执行 playbook
#
# 用法:
#   k8sctl <playbook> [ansible-playbook 参数...]   # 例: k8sctl monitor --check
#   k8sctl status                                  # 只读检查(节点/Pod/CSR/etcd/证书/GPU/PVC)
#   k8sctl list                                    # 列出 playbook/<名字>.yaml
#   k8sctl offline [层...]                         # 调 scripts/prefetch-all.sh
#   k8sctl help
#
# 加到 ~/.bashrc: alias k8sctl='bash ~/ansible-k8s/scripts/k8sctl.sh'

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INV="$REPO/inventory/hosts"

die(){ echo "k8sctl: $*" >&2; exit 1; }

usage(){ sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

need_inventory(){ [ -f "$INV" ] || die "找不到 $INV; 先 bash init.sh 生成并编辑 inventory/hosts"; }

cmd_list(){ (cd "$REPO/playbook" && ls -1 *.yaml *.yml 2>/dev/null | sed -E 's/\.ya?ml$//' | sort -u); }

cmd_status(){
  need_inventory
  command -v ansible >/dev/null 2>&1 || die "找不到 ansible"
  local remote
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
echo; echo "=== 证书到期(本机) ==="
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
}

case "${1:-}" in
  ""|-h|--help|help) usage; exit 0 ;;
  list|ls)           cmd_list; exit 0 ;;
  offline|prefetch)  shift; exec bash "$REPO/scripts/prefetch-all.sh" "$@" ;;
  status)            shift; cmd_status "$@"; exit $? ;;
esac

arg="$1"; shift
pb=""
if [[ "$arg" == *.yaml || "$arg" == *.yml ]]; then
  if [ -f "$arg" ]; then
    pb="$(cd "$(dirname "$arg")" && pwd)/$(basename "$arg")"
  elif [ -f "$REPO/playbook/$arg" ]; then
    pb="$REPO/playbook/$arg"
  fi
else
  if [ -f "$REPO/playbook/$arg.yaml" ]; then pb="$REPO/playbook/$arg.yaml"
  elif [ -f "$REPO/playbook/$arg.yml" ]; then pb="$REPO/playbook/$arg.yml"; fi
fi
[ -n "$pb" ] || die "找不到 playbook: $arg (k8sctl list 可看列表)"

need_inventory
exec ansible-playbook -i "$INV" "$pb" "$@"
