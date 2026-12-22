#!/bin/bash

# ================= 配置区域 =================
# 注: haproxy keepalived 只有 LB 节点用 —— 但放进同一次解析(下面 apt-cache depends --recurse | sort -u)
#     不会重复(公共依赖去重),LB 包与基础包合成一个 tar; init 只装显式列表(debian_offline_pkgs),
#     不含 haproxy/keepalived, 故非 LB 节点只存不装; lb-ha 在 LB 节点从同一本地源按名安装。
#     改这里的包名需同步 playbook/roles/init/tasks/debian.yaml 的 debian_offline_pkgs(不含 LB 那两个)。
OFFLINE_PKGS="socat ebtables ipset iotop sysstat ipvsadm conntrack net-tools nfs-common nfs-kernel-server libseccomp2 netcat-openbsd ca-certificates bash-completion apt-transport-https software-properties-common gcc make bzip2 unzip freeipa-client chrony rsync sshpass vim haproxy keepalived"

# 架构过滤(prefetch 按 env.yaml 的 offline_arch export ARCH; 直接跑不设=all=双架构, 与旧行为一致)
ARCH="${ARCH:-all}"
# 可选: 容器解析官方源抖动时指定 DNS, 不设则与现状完全一致
DOCKER_DNS="${DOCKER_DNS:-}"
# 体积兜底: 基础依赖 tar 正常几十~上百 MB, 小于此值(默认 1MB)判打包异常; 特殊场景可 MIN_TAR_BYTES= 调
MIN_TAR_BYTES="${MIN_TAR_BYTES:-1048576}"

# 基础镜像: 官方 ubuntu 的 jammy/noble 是滚动 tag(指向最新小版本), 没有 24.04.4 这类小版本 tag。
# Harbor 里只有 jammy/noble 时用默认即可; 要精确小版本就指定带日期 tag 或 @sha256 digest。
#   UBUNTU_IMAGE_22 / UBUNTU_IMAGE_24  如 ubuntu:jammy / ubuntu:noble / harbor.../ubuntu:noble-YYYYMMDD
#   UBUNTU_POINT_22 / UBUNTU_POINT_24  可选, 如 24.04.4; 指定后校验镜像 /etc/os-release 的 VERSION, 不匹配则失败
UBUNTU_IMAGE_22="${UBUNTU_IMAGE_22:-ubuntu:jammy}"
UBUNTU_IMAGE_24="${UBUNTU_IMAGE_24:-ubuntu:noble}"
UBUNTU_POINT_22="${UBUNTU_POINT_22:-}"
UBUNTU_POINT_24="${UBUNTU_POINT_24:-}"

# 最终存放 TAR 包的根目录 (对齐你的现状)
BASE_OUT_DIR="$(cd "$(dirname "$0")/../../offline" && pwd)/artifacts/ios-offline"
# ============================================
RC=0   # 任一 (版本×架构) 失败置 1, 脚本末尾据此非零退出(不再静默)

# 拉一次镜像就按架构打本地缓存标签, 之后复用不再重复拉。
# (docker 同一 tag 本地只能存一个平台的镜像, 双架构会互相顶掉 -> 每次都重拉; 故各架构存独立缓存标签)
ensure_image() {   # $1=镜像 $2=arch -> stdout 回显可直接 docker run 的本地缓存标签; 失败 return 1
    local image="$1" arch="$2"
    # 镜像名可能带 registry 端口、/、@sha256:...; 缓存 tag 只保留安全字符
    local cache="pkgcache/$(printf '%s__%s' "$image" "$arch" | tr -c 'A-Za-z0-9._-' '_')"
    if docker image inspect "$cache" >/dev/null 2>&1; then
        echo " -> 复用本地镜像缓存 $cache(跳过拉取)" >&2
    else
        echo " -> 首次拉取 $image [$arch] 并打本地缓存标签 $cache ..." >&2
        docker pull --platform "linux/$arch" "$image" >&2 || return 1
        docker tag "$image" "$cache" >&2 || return 1
    fi
    echo "$cache"
}

ubuntu_image_for() {
    case "$1" in
        22.04) echo "$UBUNTU_IMAGE_22" ;;
        24.04) echo "$UBUNTU_IMAGE_24" ;;
        *)     echo "ubuntu:$1" ;;
    esac
}

ubuntu_point_for() {
    case "$1" in
        22.04) echo "$UBUNTU_POINT_22" ;;
        24.04) echo "$UBUNTU_POINT_24" ;;
    esac
}

download_ubuntu_pkg() {
    local ubuntu_version=$1  # 22.04 或 24.04
    local arch=$2            # amd64 或 arm64
    local tag_name=$3        # x86_64 或 arm64
    local image_ref point
    image_ref="$(ubuntu_image_for "$ubuntu_version")"
    point="$(ubuntu_point_for "$ubuntu_version")"
    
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
    if ! img="$(ensure_image "$image_ref" "$arch")"; then
        echo " ❌ [ 失败 ] Ubuntu $ubuntu_version [$arch] 镜像拉取失败($image_ref, 网络/DNS?)。"
        rm -rf "$tmp_save_dir"; RC=1; return
    fi

    # 打印实际小版本; 指定了 UBUNTU_POINT_xx 时校验, 避免把 noble(24.04.5) 当 24.04.4 用
    local actual_version
    actual_version="$(docker run --rm --platform "linux/$arch" "$img" sh -c '. /etc/os-release; printf "%s" "$VERSION"' 2>/dev/null || true)"
    echo " -> 基础镜像 $image_ref 实际小版本: ${actual_version:-未取到}"
    if [ -n "$point" ]; then
        case "$actual_version" in
            "$point"|"$point "*) ;;
            *)
                echo " ❌ [ 失败 ] Ubuntu $ubuntu_version [$arch] 要求小版本 $point, 但 $image_ref 是 '${actual_version:-未知}'。"
                echo "    请用 UBUNTU_IMAGE_24/UBUNTU_IMAGE_22 指定对应日期的 tag 或 digest 后再跑。"
                rm -rf "$tmp_save_dir"; RC=1; return
                ;;
        esac
    fi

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
            # 三个 ncurses 库严格绑定版本，不能只下载宽字符库。
            apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances $OFFLINE_PKGS libncurses6 libncursesw6 libtinfo6 > /tmp/deps
            grep '^[a-z0-9]' /tmp/deps | sort -u > /tmp/packages
            test -s /tmp/packages
            apt-get download \$(cat /tmp/packages) 2>errors.txt
            apt-ftparchive packages . > Packages
            for pkg in $OFFLINE_PKGS libncurses6 libncursesw6 libtinfo6; do
                grep -qxF \"Package: \$pkg\" Packages || { echo 缺少软件包: \$pkg; exit 1; }
            done
            test \"\$(dpkg-deb -f libncurses6_*.deb Version)\" = \"\$(dpkg-deb -f libtinfo6_*.deb Version)\"
            test \"\$(dpkg-deb -f libncursesw6_*.deb Version)\" = \"\$(dpkg-deb -f libtinfo6_*.deb Version)\"
        "

    local rc=$?
    # 容器退出码 + 索引存在 + 实际下到的 deb 数, 都过才算成功(防「下 0 个包却打印成功」的静默空包)
    local deb_cnt
    deb_cnt=$(ls -1 "$tmp_save_dir"/*.deb 2>/dev/null | wc -l)
    if [ "$rc" -ne 0 ] || [ ! -f "$tmp_save_dir/Packages" ] || [ "$deb_cnt" -eq 0 ]; then
        echo " ❌ [ 失败 ] Ubuntu $ubuntu_version 下载异常(退出码=$rc, 下到 deb=$deb_cnt); 保留 $tmp_save_dir 供排查。"
        RC=1; return
    fi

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

# 执行矩阵下载(按 ARCH 过滤: 声明单架构就只下那个)
case "$ARCH" in amd64|all) download_ubuntu_pkg "22.04" "amd64" "x86_64" ;; esac
case "$ARCH" in arm64|all) download_ubuntu_pkg "22.04" "arm64" "arm64"  ;; esac
echo -e "\n"
case "$ARCH" in amd64|all) download_ubuntu_pkg "24.04" "amd64" "x86_64" ;; esac
case "$ARCH" in arm64|all) download_ubuntu_pkg "24.04" "arm64" "arm64"  ;; esac
exit $RC
