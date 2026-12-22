#!/bin/bash
# 两个 Ubuntu 下载入口共用，命令行架构优先于预取脚本传入的 ARCH。
ARCH="${1:-${ARCH:-all}}"
case "$ARCH" in
    amd64) ARCH_PAIRS="amd64:x86_64" ;;
    arm64) ARCH_PAIRS="arm64:arm64" ;;
    all)   ARCH_PAIRS="amd64:x86_64 arm64:arm64" ;;
    *) echo "用法: bash $0 [amd64|arm64|all]" >&2; return 1 ;;
esac
DOCKER_DNS="${DOCKER_DNS:-}"
# 改小版本时同时覆盖镜像和期望版本；可指定 Harbor 地址或 digest。
UBUNTU_IMAGE_22="${UBUNTU_IMAGE_22:-ubuntu:jammy-20261214.1}"
UBUNTU_IMAGE_24="${UBUNTU_IMAGE_24:-ubuntu:noble-20260905}"
UBUNTU_POINT_22="${UBUNTU_POINT_22:-22.04.5}"
UBUNTU_POINT_24="${UBUNTU_POINT_24:-24.04.4}"

# 拉一次镜像就按架构打本地缓存标签, 之后复用不再重复拉。
# (docker 同一 tag 本地只能存一个平台的镜像, 双架构会互相顶掉 -> 每次都重拉; 故各架构存独立缓存标签)
ensure_image() {   # $1=镜像 $2=arch -> stdout 回显可直接 docker run 的本地缓存标签; 失败 return 1
    local image="$1" arch="$2"
    # 镜像名可能带 registry 端口、/、@sha256:...; 缓存 tag 只保留安全字符
    local cache="pkgcache/$(printf '%s__%s' "$image" "$arch" | sha256sum | cut -d' ' -f1)"
    if docker image inspect "$cache" >/dev/null 2>&1; then
        echo " -> 复用本地镜像缓存 $cache(跳过拉取)" >&2
    else
        echo " -> 首次拉取 $image [$arch] 并打本地缓存标签 $cache ..." >&2
        docker pull --platform "linux/$arch" "$image" >&2 || return 1
        docker tag "$image" "$cache" >&2 || return 1
    fi
    echo "$cache"
}

ubuntu_checked_image() {
    local image point img actual arch="$2"
    case "$1" in
        22.04) image="$UBUNTU_IMAGE_22"; point="$UBUNTU_POINT_22" ;;
        24.04) image="$UBUNTU_IMAGE_24"; point="$UBUNTU_POINT_24" ;;
        *) return 1 ;;
    esac
    img=$(ensure_image "$image" "$arch") || return 1
    actual=$(docker run --rm --platform "linux/$arch" "$img" sh -c '. /etc/os-release; printf "%s" "$VERSION"') || return 1
    echo " -> 基础镜像 $image [$arch]: $actual" >&2
    case "$actual" in
        "$point"|"$point "*) printf '%s\n' "$img" ;;
        *) echo "镜像版本不符，期望 $point，停止本次打包。" >&2; return 1 ;;
    esac
}

# 从最终离线索引生成包名、版本、架构三列清单，随 tar 分发。
ubuntu_manifest() {
    awk '/^Package: / {pkg=$2; arch=ver=""}
         /^Version: / {ver=$2}
         /^Architecture: / {arch=$2}
         pkg && ver && arch {print pkg "\t" ver "\t" arch; pkg=""}' "$1/Packages" > "$1/package-versions.tsv" &&
        test -s "$1/package-versions.tsv"
}
