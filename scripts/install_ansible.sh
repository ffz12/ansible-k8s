#!/bin/bash
# ==========================================================
# 离线安装 Ansible: 在目标主机上自动识别【系统 + 架构】, 选对应离线包安装
#   支持: Kylin V10 / openEuler / Ubuntu 22.04 / Ubuntu 24.04, x86_64 / arm64
#   用法: bash install_ansible.sh [离线包目录]
#         不给目录时, 自动在以下位置找 ansible_*.tar.gz:
#           脚本同级/ansible-pkg-install、仓库 offline/ansible-pkg-install、脚本同级
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=========================================================="
echo " 离线安装 Ansible (自动识别系统 + 架构)"
echo "=========================================================="

# ---------- 1. 识别架构 ----------
case "$(uname -m)" in
    x86_64|amd64)   ARCH="x86_64" ;;
    aarch64|arm64)  ARCH="arm64"  ;;
    *) echo " ❌ 不支持的架构: $(uname -m)"; exit 1 ;;
esac

# ---------- 2. 识别系统 ----------
if [ ! -r /etc/os-release ]; then
    echo " ❌ 读不到 /etc/os-release, 无法识别系统"; exit 1
fi
. /etc/os-release
OS_ID="$(echo "${ID:-}" | tr 'A-Z' 'a-z')"

case "$OS_ID" in
    kylin)     PKG_PREFIX="ansible_kylin_${ARCH}";    FAMILY="rhel" ;;
    openeuler) PKG_PREFIX="ansible_openeuler_${ARCH}"; FAMILY="rhel" ;;
    ubuntu)
        MAJOR="${VERSION_ID%%.*}"
        PKG_PREFIX="ansible_ubuntu${MAJOR}_${ARCH}"
        FAMILY="debian" ;;
    *) echo " ❌ 暂不支持的系统: ID=${ID:-未知} (仅支持 kylin/openEuler/ubuntu)"; exit 1 ;;
esac

echo " -> 系统: ${PRETTY_NAME:-$ID}   架构: $ARCH"
echo " -> 匹配离线包前缀: ${PKG_PREFIX}.tar.gz"

# ---------- 3. 定位离线包 ----------
PKG_DIR="$1"
if [ -z "$PKG_DIR" ]; then
    for d in "$SCRIPT_DIR/ansible-pkg-install" "$SCRIPT_DIR/../offline/ansible-pkg-install" "$SCRIPT_DIR"; do
        if [ -f "$d/${PKG_PREFIX}.tar.gz" ]; then PKG_DIR="$d"; break; fi
    done
fi
TARBALL="$PKG_DIR/${PKG_PREFIX}.tar.gz"
if [ -z "$PKG_DIR" ] || [ ! -f "$TARBALL" ]; then
    echo " ❌ 没找到离线包 ${PKG_PREFIX}.tar.gz"
    echo "    请把离线包放到脚本同级(或其 ansible-pkg-install/ 子目录), 或用: bash $0 <离线包目录>"
    exit 1
fi
echo " -> 使用离线包: $TARBALL"

# ---------- 4. 解压 (兼容带顶层目录 / 平铺两种打包方式) ----------
WORK_DIR="$(mktemp -d /tmp/ansible-offline.XXXXXX)" || exit 1
trap 'rm -rf "$WORK_DIR"' EXIT
tar -xzf "$TARBALL" -C "$WORK_DIR" || { echo " ❌ 解压失败"; exit 1; }

# ---------- 5. 安装 ----------
if [ "$FAMILY" = "rhel" ]; then
    mapfile -t RPMS < <(find "$WORK_DIR" -name '*.rpm')
    if [ "${#RPMS[@]}" -eq 0 ]; then echo " ❌ 包内没有 rpm"; exit 1; fi
    echo " -> 离线安装 ${#RPMS[@]} 个 rpm ..."
    # 只用本地文件, 禁用一切网络 repo; localinstall 会自动处理安装顺序
    if command -v yum >/dev/null 2>&1; then
        yum localinstall -y --disablerepo='*' "${RPMS[@]}" || rpm -Uvh --force "${RPMS[@]}"
    else
        rpm -Uvh --force "${RPMS[@]}"
    fi
else
    set -e
    export DEBIAN_FRONTEND=noninteractive
    # 只加载本次离线包的索引，不改系统源，也不复用旧的 APT 列表。
    mapfile -t indexes < <(find "$WORK_DIR" -type f -name Packages)
    if (( ${#indexes[@]} != 1 )) || [[ ! -s "${indexes[0]}" ]]; then
        echo ' ❌ 离线包缺少有效的唯一 Packages 索引，请重新制作离线包。' >&2
        exit 1
    fi
    repo=$(dirname "${indexes[0]}")
    # mktemp 默认 0700；允许 _apt 穿过目录并读取索引和 deb，不开放目录写权限。
    find "$WORK_DIR" -type d -exec chmod 0711 {} +
    find "$repo" -type f \( -name Packages -o -name '*.deb' \) -exec chmod 0644 {} +
    mkdir -p "$WORK_DIR/lists/partial"
    chmod 0711 "$WORK_DIR/lists"
    printf 'deb [trusted=yes] file:%s ./\n' "$repo" > "$WORK_DIR/local.list"
    apt_opts=(
        -o "Dir::Etc::sourcelist=$WORK_DIR/local.list" -o Dir::Etc::sourceparts=-
        -o "Dir::State::lists=$WORK_DIR/lists" -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache=
        -o APT::Get::allow-downgrades=false --no-remove
    )
    apt-get "${apt_opts[@]}" -o APT::Update::Error-Mode=any update
    # 只请求 ansible；其余 deb 由 APT 按需选取，禁止降级和删除。
    apt-get "${apt_opts[@]}" -s -y install ansible
    apt-get "${apt_opts[@]}" -y install ansible
fi

# ---------- 6. 验证 ----------
echo "----------------------------------------------------------"
if version=$(ansible --version); then
    echo " 🌟 [ 成功 ] ${version%%$'\n'*}"
else
    echo " ❌ [ 失败 ] 未检测到 ansible 命令, 请查看上面的安装报错"
    exit 1
fi
