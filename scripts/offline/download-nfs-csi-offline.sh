#!/bin/bash
# =============================================================================
#  download-nfs-csi-offline.sh —— 在【有网】机器上拉 NFS CSI Driver 的镜像,
#  存进 offline/artifacts/nfs-csi/images/<架构>/<镜像>-<tag>.tar.gz(与 roles/nfs-csi 对齐)。
#
#  镜像列表取 versions.env 的 NFS_CSI_IMAGES(= defaults.yaml 的 nfs_csi_images), 没有则用下面兜底。
#  用法: bash scripts/offline/download-nfs-csi-offline.sh      架构: ARCH=amd64(默认 all)
#  依赖: skopeo
# =============================================================================
set -e
[ -f "$(dirname "$0")/versions.env" ] && . "$(dirname "$0")/versions.env"
: "${NFS_CSI_IMAGES:=csi-node-driver-registrar:v2.17.0 csi-provisioner:v6.3.0 csi-resizer:v2.2.1 csi-snapshotter:v8.6.0 livenessprobe:v2.19.0 nfsplugin:v4.13.5}"
SRC="${NFS_CSI_SRC:-k8s.m.daocloud.io/sig-storage}"   # = registry.k8s.io/sig-storage

OFFLINE="$(cd "$(dirname "$0")/../../offline" && pwd)"
DST="$OFFLINE/artifacts/nfs-csi/images"
case "${ARCH:-all}" in
  all) ARCHS="amd64 arm64" ;; amd64|arm64) ARCHS="$ARCH" ;;
  *) echo "ARCH 只能是 all / amd64 / arm64, 当前: $ARCH"; exit 1 ;;
esac
command -v skopeo >/dev/null 2>&1 || { echo "缺 skopeo: apt install -y skopeo 或 yum install -y skopeo"; exit 1; }

for a in $ARCHS; do
  mkdir -p "$DST/$a"
  for img in $NFS_CSI_IMAGES; do
    out="$DST/$a/${img/:/-}.tar.gz"
    if [ -s "$out" ]; then echo "已存在, 跳过: $a/$(basename "$out")"; continue; fi
    echo ">>> skopeo copy $SRC/$img ($a)"
    for i in 1 2 3; do
      if skopeo copy --override-os linux --override-arch "$a" \
           "docker://$SRC/$img" "docker-archive:${out%.gz}:registry.k8s.io/sig-storage/$img"; then
        gzip -f "${out%.gz}"; break
      fi
      rm -f "${out%.gz}"; [ "$i" = 3 ] && { echo "✗ $img ($a) 多次失败"; exit 1; }; sleep 5
    done
  done
done
echo; echo "完成:"; find "$DST" -name '*.tar.gz' -exec ls -lh {} \;
