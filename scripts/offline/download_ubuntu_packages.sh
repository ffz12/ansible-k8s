#!/bin/bash

# ================= 配置区域 =================
# 注: haproxy keepalived 只有 LB 节点用 —— 但放进同一次解析(下面 apt-cache depends --recurse | sort -u)
#     不会重复(公共依赖去重),LB 包与基础包合成一个 tar; init 只装显式列表(debian_offline_pkgs),
#     不含 haproxy/keepalived, 故非 LB 节点只存不装; lb-ha 在 LB 节点从同一本地源按名安装。
#     改这里的包名需同步 playbook/roles/init/tasks/debian.yaml 的 debian_offline_pkgs(不含 LB 那两个)。
OFFLINE_PKGS="socat ebtables ipset iotop sysstat ipvsadm conntrack net-tools nfs-common nfs-kernel-server libseccomp2 netcat-openbsd ca-certificates bash-completion apt-transport-https software-properties-common gcc make bzip2 unzip freeipa-client chrony rsync sshpass vim vim-tiny haproxy keepalived"

source "$(dirname "${BASH_SOURCE[0]}")/ubuntu-offline-common.sh" || exit 1
# 体积兜底: 基础依赖 tar 正常几十~上百 MB, 小于此值(默认 1MB)判打包异常; 特殊场景可 MIN_TAR_BYTES= 调
MIN_TAR_BYTES="${MIN_TAR_BYTES:-1048576}"

# 最终存放 TAR 包的根目录 (对齐你的现状)
BASE_OUT_DIR="$(cd "$(dirname "$0")/../../offline" && pwd)/artifacts/ios-offline"
# ============================================
RC=0   # 任一 (版本×架构) 失败置 1, 脚本末尾据此非零退出(不再静默)

download_ubuntu_pkg() {
    local ubuntu_version=$1  # 22.04 或 24.04
    local arch=$2            # amd64 或 arm64
    local tag_name=$3        # x86_64 或 arm64
    # 提取主版本号：22.04 -> 22
    local major_version=$(echo "$ubuntu_version" | cut -d'.' -f1)
    local tmp_save_dir="$BASE_OUT_DIR/ubuntu${major_version}_tmp"
    local tar_name="ubuntu${major_version}_${tag_name}.tar.gz"

    echo "=========================================================="
    echo " 开始下载 Ubuntu $ubuntu_version [ 架构: $arch -> $tag_name ]"
    echo "=========================================================="

    rm -rf "$tmp_save_dir"
    mkdir -p "$tmp_save_dir"
    mkdir -p "$BASE_OUT_DIR"

    local img
    img=$(ubuntu_checked_image "$ubuntu_version" "$arch") || { RC=1; return; }

    # 仅用于备齐离线仓库，不要求目标机主动升级或安装这些包。
    local ssl_lib=libssl3
    [[ $ubuntu_version == 24.04 ]] && ssl_lib=libssl3t64
    local ncurses="libtinfo6 libncurses6 libncursesw6 ncurses-base ncurses-bin ncurses-term"
    local required="$OFFLINE_PKGS $ncurses openssl $ssl_lib vim-common vim-runtime"

    docker run --rm ${DOCKER_DNS:+--dns "$DOCKER_DNS"} \
        --platform "linux/$arch" \
        -v "$tmp_save_dir":/tmp/download \
        "$img" \
        sh -ec "
            export DEBIAN_FRONTEND=noninteractive
            apt-get -o APT::Update::Error-Mode=any update -qq
            apt-get install -y -qq apt-utils dpkg-dev >/dev/null

            cd /tmp/download
            echo ' -> 正在分析依赖并下载包...'
            apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances $required > /tmp/deps
            grep '^[a-z0-9]' /tmp/deps | sort -u > /tmp/packages
            test -s /tmp/packages
            apt-get download \$(cat /tmp/packages) 2>errors.txt
            apt-ftparchive packages . > Packages
            for pkg in $required; do
                grep -qxF \"Package: \$pkg\" Packages || { echo 缺少软件包: \$pkg; exit 1; }
            done
        "

    local rc=$?
    # 容器退出码 + 索引存在 + 实际下到的 deb 数, 都过才算成功(防「下 0 个包却打印成功」的静默空包)
    local deb_cnt
    deb_cnt=$(ls -1 "$tmp_save_dir"/*.deb 2>/dev/null | wc -l)
    if [ "$rc" -ne 0 ] || [ ! -f "$tmp_save_dir/Packages" ] || [ "$deb_cnt" -eq 0 ]; then
        echo " ❌ [ 失败 ] Ubuntu $ubuntu_version 下载异常(退出码=$rc, 下到 deb=$deb_cnt); 保留 $tmp_save_dir 供排查。"
        RC=1; return
    fi

    ubuntu_manifest "$tmp_save_dir" || { RC=1; return; }
    # 按同一源包的二进制包组核对版本，报出缺失或不一致的具体包。
    local group
    for group in "$ncurses" "openssl $ssl_lib" "vim vim-common vim-runtime vim-tiny"; do
        awk -v group="$group" '
            { version[$1]=$2 }
            END {
                n=split(group, names, " ")
                for (i=1; i<=n; i++) {
                    pkg=names[i]
                    if (!(pkg in version)) {
                        print "缺少软件包:", pkg; bad=1
                    } else if (version[pkg] != version[names[1]]) {
                        print "版本不一致:", pkg, version[pkg], "期望与", names[1], version[names[1]], "一致"; bad=1
                    }
                }
                exit bad
            }' "$tmp_save_dir/package-versions.tsv" || { RC=1; return; }
    done
    echo " -> 容器内下载完成($deb_cnt 个 deb)，开始在宿主机打包..."
    # 用 -C 进目录打包, 比 cd + ./* 稳(避免 glob/cwd 出错只打进索引)
    tar -C "$tmp_save_dir" -czf "$BASE_OUT_DIR/$tar_name" .
    local in_tar
    in_tar=$(tar tzf "$BASE_OUT_DIR/$tar_name" 2>/dev/null | grep -c '\.deb$')
    if [ "$in_tar" -ne "$deb_cnt" ]; then
        echo " ❌ [ 失败 ] 打包后 deb 数不符(源 $deb_cnt / tar $in_tar); 保留 $tmp_save_dir 供排查。"
        rm -f "$BASE_OUT_DIR/$tar_name"; RC=1; return
    fi
    # 体积兜底: 数量对得上但 tar 异常小(损坏/内容不全)也判失败
    local tar_bytes
    tar_bytes=$(stat -c%s "$BASE_OUT_DIR/$tar_name" 2>/dev/null || echo 0)
    if [ "$tar_bytes" -lt "$MIN_TAR_BYTES" ]; then
        echo " ❌ [ 失败 ] tar 体积异常偏小(${tar_bytes}B < ${MIN_TAR_BYTES}B), 疑似打包不全; 保留 $tmp_save_dir 供排查。"
        rm -f "$BASE_OUT_DIR/$tar_name"; RC=1; return
    fi
    rm -rf "$tmp_save_dir"
    echo " 🌟 [ 成功 ] 离线 Tar 包已生成($in_tar 个 deb, $((tar_bytes/1024/1024))MB): $BASE_OUT_DIR/$tar_name"
}

for version in 22.04 24.04; do
    for pair in $ARCH_PAIRS; do
        download_ubuntu_pkg "$version" "${pair%%:*}" "${pair##*:}"
    done
done
exit "$RC"
