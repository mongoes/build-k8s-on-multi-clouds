#!/bin/bash
# 脚本功能：检查K8S基建就绪，可用于数数服务部署
# 预计耗时：5min
# 检查项包含：
#1. kubectl检查
#2. K8S集群连通性检查
#3. Kyverno K8S兼容性检查
#4. K8S所属环境检查
#5. 节点组业务规划选择
#6. 块存储StorageClass就绪检查(te-disk)
#7. 网络存储StorageClass就绪检查(te-nfs)
#8. Pod部署启动检查(并发探测所有节点池)
#9. 节点池与节点配置检查
#10. 节点组契约校验(规格/付费类型/污点 vs 池名声明)
#11. 本地服务器访问Pod网络连通性检查(兼容性验证)
#12. 本地服务器访问Kubernetes Service连通性检查(NodePort)
#13. Pod访问本地服务器网络连通性检查
#14. Pod访问数数公网仓库连通性检查(严格HTTPS)
#15. Pod访问集群内MySQL连通性检查(混合部署网络错配探测)
#16. Pod访问集群内云主机延迟检查(<50ms, TCP握手近似RTT)
#17. 端到端存储验证(块存储 te-disk, RWO: PVC->单Pod挂载->读写)
#18. 端到端存储验证(文件存储 te-nfs, RWX: PVC->单Pod挂载->读写)
#19. 端到端存储验证(文件存储 te-nfs, RWX跨节点共享读写)
#20. 测试PV清理(精确识别，可确认后回收)
#    (端到端 SC->PVC->Pod 起服为存储服务就绪的唯一金标准)

# ==================== 配置部分 ====================
# 本次运行时间戳: 日志与测试物料目录共用同一戳, 便于一一对应
RUN_TS="$(date +'%Y-%m-%d_%H%M%S')"
LOG_FILE="k8sAvailCheckResult_${RUN_TS}.log"
# 测试物料与异常详情落盘目录(与日志同级, 绝对路径)。
# 即使脚本回收了测试资源, 用户仍可凭此目录下的 yaml/describe 用 kubectl apply -f 复现并排查。
ARTIFACT_DIR="$(pwd)/k8sAvailCheckArtifacts_${RUN_TS}"
NAMESPACE="debug"
# 脚本完成标志：用于EXIT trap判断是否异常退出，异常退出时清理残留测试资源
SCRIPT_COMPLETED=false
MAIN_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVERLESS_MODE="Standard"
K8S_CHECK_SCOPE="${K8S_CHECK_SCOPE:-auto}"
PROBE_ID_SUFFIX="$(date +'%H%M%S')-$$"
PROBE_LABEL="serverless-avail-probe"
PROBE_RUN_LABEL="sl-$(date +'%Y%m%d-%H%M%S')-$$"
PROBE_NAME="serverless-avail-probe-${RUN_TS}"
TARGET_NODE_SELECTOR_PROBE_POD=""
DISK_PVC="serverless-avail-disk-${RUN_TS}"
NFS_PVC="serverless-avail-nfs-${RUN_TS}"
NGINX_IMAGE="docker-ta.thinkingdata.cn/te/nginx:1.20"
SERVERLESS_PROBE_IMAGE="${SERVERLESS_PROBE_IMAGE:-$NGINX_IMAGE}"
# Pod 必须能够通过 HTTPS 访问两个业务制品仓库。严禁构造 HTTP 地址或在重定向时降级到 HTTP。
PUBLIC_REPOSITORY_URLS=(
    "https://ta-repository.oss-accelerate.aliyuncs.com/"
    "https://docker-ta.thinkingdata.cn/"
)
PUBLIC_REPOSITORY_CONNECT_TIMEOUT="${PUBLIC_REPOSITORY_CONNECT_TIMEOUT:-5}"
PUBLIC_REPOSITORY_MAX_TIME="${PUBLIC_REPOSITORY_MAX_TIME:-15}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-180}"
SERVERLESS_DOMAINS=()
READY_SERVERLESS_DOMAINS=()
SERVERLESS_READY_POD=""
SERVERLESS_WAIT_REASON=""
STANDARD_NODES=()
STANDARD_NODE_COUNT=0
AWS_TOOL_BASE_URL="https://download-thinkingdata.oss-cn-shanghai.aliyuncs.com/ta/tools"
AWS_SPECIAL_ACTION_TIMEOUT=300
AWS_NODEPOOL_ACTION_MAX_ATTEMPTS=3
AWS_NODEPOOL_READY_TIMEOUT=300
AWS_NODEPOOL_CANCELLED_RC=10
# AWS NodePool创建脚本使用不可变版本化路径，避免固定“latest”对象在主、子
# 脚本分批发布时产生SHA错配。旧固定路径继续保留，供人工获取最新脚本。
K8S_AVAIL_RELEASE="v3.0.20261130.1"
AWS_AUTO_BUILD_NODEPOOL_URL="${AWS_TOOL_BASE_URL}/kubernetes/readiness/releases/${K8S_AVAIL_RELEASE}/auto_build_nodepool.sh"
# 固定为当前本地权威auto_build_nodepool.sh的SHA256。发布OSS物料和主脚本时必须
# 成对同步；任一端不匹配时安全阻断。
AWS_AUTO_BUILD_NODEPOOL_SHA256="d16207befb7e0f788e496b023d2029b5ae29aa1bf4d59fa36cddae2922dae81e"
AWS_STORAGE_REPAIR_NEEDED=false
AWS_STORAGE_REPAIR_REASONS=""
AWS_CONSOLIDATION_CANDIDATES=""

# ==================== kubectl版本与物料 ====================
# 能读取Server Version时按Server minor选择经过验证的kubectl版本；
# 未安装kubectl或Server不可读时，固定回退v1.36.0，不猜测中间版本。
KUBECTL_DEFAULT_RELEASE="v1.36.0"
KUBECTL_OSS_RELEASE_BASE="${AWS_TOOL_BASE_URL}/kubernetes/release"
K8S_VERSION="1.36"
K8S_MAJOR_VERSION="1"
K8S_MINOR_VERSION="36"
# 可用性检查统一从数数镜像仓库拉取, 与实际服务部署来源保持一致(不再走 docker hub / GCR 备用)。
# 若从此仓库拉取失败, 大概率是容器集群网络策略未放行, 视为不符合部署需求并强提示。
# 拉取失败时的统一强提示文案(容器集群网络策略未放行 docker-ta.thinkingdata.cn)
IMAGE_PULL_FAIL_HINT="从 docker-ta.thinkingdata.cn 仓库拉取镜像失败，不符合部署需求，请确认容器集群访问配置妥当&&放行后重试检查。"

# ==================== 期望节点池规划（按云平台差异化映射） ====================
# 背景: on-demand(按量付费)/spot 弹性节点池默认期望节点数为0,空闲时无任何节点对象,
#       kubectl get nodes 无法发现 -> 无法证明集群具备弹性扩容能力。
#       故 Pod部署启动检查 主动为每个期望节点池起服探测(逼弹性池 autoscaler 0->1),
#       验证"各节点池能否调度起 Pod"(只验可调度性,不再做规格/付费类型契约校验)。
#
# 各云平台节点池规划存在客观差异(由各家弹性能力决定),按 detect_cloud_platform
# 结果选择对应映射。节点池名须与节点 node.k8s.te/nodepool-name 标签一致。
#  - alibaba/huawei : 4池。阿里 ACK 在 spot 资源不足时自动 fallback 到 on-demand,
#                     故无需独立 od-32c128g 池
#  - tencent/volc   : 5池(reserved/od/spot 全谱)
#  - google(GKE)/aws(EKS): 无原生包年包月(reserved)实例,常驻节点运维可能命名为 reserved-*
#                     或 od-*。故 4c32g/32c128g 两档各为"reserved 或 od 二选一"(用 | 分隔的
#                     OR 组,组内任一别名可调度即算该档通过),spot-32c128g 唯一。
#                     NodePool创建子脚本成功返回后继续本轮标准检查，因此AWS同样使用该OR契约。
#  - 未覆盖云平台    : 用 google 风格的 od 三池兜底
#  - 物理机/自建     : 不检查节点池(映射为空),仅起一个无 nodeSelector 的 Pod
# OR 组语法: 同一档的多个候选用 | 连接(无空格),如 reserved-4c32g|od-4c32g;不同档用空格分隔。
# 云厂商默认规划仅作为未选择业务方案、输入超时或物理机环境时的来源；托管云在运行时
# 由第二层业务规划覆写 get_expected_nodepools，确保探测与契约对账使用同一份标准。
get_cloud_default_nodepools() {
    case "$1" in
    *alibaba* | *ali* | *huawei*)
        echo "reserved-4c32g od-4c32g reserved-32c128g spot-32c128g"
        ;;
    *tencent* | *volc*)
        echo "reserved-4c32g od-4c32g reserved-32c128g od-32c128g spot-32c128g"
        ;;
    *google* | *aws*)
        echo "reserved-4c32g|od-4c32g reserved-32c128g|od-32c128g spot-32c128g"
        ;;
    vmware | kvm | qemu | baremetal)
        echo ""
        ;;
    *) # 未覆盖云平台(azure 等)用 google 风格 od 三池兜底
        echo "od-4c32g od-32c128g spot-32c128g" ;;
    esac
}

# 本次运行的业务节点组规划上下文。只在内存中生效，不写入任何集群或本地配置文件。
NODEPOOL_PLAN_SELECTED=false
NODEPOOL_PLAN_EFFECTIVE=""
NODEPOOL_PLAN_LABEL=""
NODEPOOL_PLAN_BASELINE=""
NODEPOOL_PLAN_SOURCE=""
NODEPOOL_PLAN_INPUT_TIMEOUT=300
NODEPOOL_PLAN_MAX_ATTEMPTS=3

get_expected_nodepools() {
    if [[ "$NODEPOOL_PLAN_SELECTED" == true ]]; then
        printf '%s\n' "$NODEPOOL_PLAN_EFFECTIVE"
    else
        get_cloud_default_nodepools "$1"
    fi
}

_nodepool_plan_is_managed_platform() {
    case "$1" in
    vmware | kvm | qemu | baremetal) return 1 ;;
    *) return 0 ;;
    esac
}

_nodepool_plan_normalize_input() {
    local raw="$1" token billing spec
    local tokens=() normalized=()
    read -r -a tokens <<<"$raw"
    [[ ${#tokens[@]} -gt 0 ]] || return 1

    for token in "${tokens[@]}"; do
        if [[ "$token" =~ ^(reserved|od|on-demand|spot)-([0-9]+c[0-9]+g)$ ]]; then
            billing="${BASH_REMATCH[1]}"
            spec="${BASH_REMATCH[2]}"
            token="${billing}-${spec}"
            [[ " ${normalized[*]-} " == *" ${token} "* ]] || normalized+=("$token")
        else
            return 1
        fi
    done
    printf '%s\n' "${normalized[*]}"
}

_nodepool_plan_expand_for_platform() {
    local platform="$1" raw="$2" token candidate billing spec candidate_billing candidate_spec
    local tokens=() effective=() regular_specs=()
    read -r -a tokens <<<"$raw"

    for token in "${tokens[@]}"; do
        [[ "$token" =~ ^(reserved|od|on-demand|spot)-([0-9]+c[0-9]+g)$ ]] || return 1
        billing="${BASH_REMATCH[1]}"
        spec="${BASH_REMATCH[2]}"
        if [[ "$platform" == *google* || "$platform" == *aws* ]] && [[ "$billing" == reserved || "$billing" == od || "$billing" == on-demand ]]; then
            if [[ " ${regular_specs[*]-} " != *" ${spec} "* ]]; then
                # 自定义输入若沿用历史 on-demand 池名，则把它保留为 OR 候选；
                # 预制和仅含 reserved/od 的输入维持既有两候选展示。
                local has_on_demand=false
                for candidate in "${tokens[@]}"; do
                    [[ "$candidate" =~ ^(reserved|od|on-demand|spot)-([0-9]+c[0-9]+g)$ ]] || continue
                    candidate_billing="${BASH_REMATCH[1]}"
                    candidate_spec="${BASH_REMATCH[2]}"
                    [[ "$candidate_billing" == on-demand && "$candidate_spec" == "$spec" ]] && has_on_demand=true
                done
                if $has_on_demand; then
                    effective+=("reserved-${spec}|od-${spec}|on-demand-${spec}")
                else
                    effective+=("reserved-${spec}|od-${spec}")
                fi
                regular_specs+=("$spec")
            fi
        else
            effective+=("$token")
        fi
    done

    # 腾讯/火山的高开销预制方案保留原有 od-32c128g 要求；自定义输入不擅自追加池。
    if [[ "$NODEPOOL_PLAN_SOURCE" == preset ]] && [[ "$platform" == *tencent* || "$platform" == *volc* ]] &&
        [[ " ${effective[*]-} " == *' reserved-32c128g '* ]] && [[ " ${effective[*]-} " == *' spot-32c128g '* ]] &&
        [[ " ${effective[*]-} " != *' od-32c128g '* ]]; then
        local expanded=()
        for token in "${effective[@]}"; do
            expanded+=("$token")
            [[ "$token" == reserved-32c128g ]] && expanded+=("od-32c128g")
        done
        effective=("${expanded[@]}")
    fi
    printf '%s\n' "${effective[*]}"
}

_nodepool_plan_record_selection() {
    local status="$1" detail="$2"
    record_result "节点组业务规划" "$status" "$detail"
}

_log_nodepool_plan_platform_semantics() {
    local platform="$1"
    [[ "$platform" == *google* || "$platform" == *aws* ]] &&
        log_info "  说明：该云无原生reserved容器实例，同规格reserved/od任一可调度即通过"
    return 0
}

_nodepool_plan_apply() {
    local platform="$1" raw="$2" label="$3" source="$4" normalized
    normalized=$(_nodepool_plan_normalize_input "$raw") || return 1
    NODEPOOL_PLAN_SOURCE="$source"
    NODEPOOL_PLAN_BASELINE="$normalized"
    NODEPOOL_PLAN_EFFECTIVE=$(_nodepool_plan_expand_for_platform "$platform" "$normalized")
    NODEPOOL_PLAN_LABEL="$label"
    NODEPOOL_PLAN_SELECTED=true
    return 0
}

select_predefined_nodepool_plan() {
    local platform="$1" choice="$2" raw label
    case "$choice" in
    1)
        label="Agent基础服务"
        raw="reserved-4c32g od-4c32g"
        ;;
    2)
        label="运营 / 数据开发"
        raw="reserved-8c32g od-8c32g"
        ;;
    3)
        label="Trino / StarRocks等高开销服务"
        raw="reserved-32c128g spot-32c128g"
        ;;
    4)
        label="基础服务 + 高开销服务"
        raw="reserved-4c32g od-4c32g reserved-32c128g spot-32c128g"
        ;;
    *) return 1 ;;
    esac
    _nodepool_plan_apply "$platform" "$raw" "$label" preset || return 1
    log_success "已选择业务规划：${NODEPOOL_PLAN_LABEL}"
    log_info "  业务基准节点组：${NODEPOOL_PLAN_BASELINE}"
    log_info "  本云实际检查节点组：${NODEPOOL_PLAN_EFFECTIVE}"
    _log_nodepool_plan_platform_semantics "$platform"
    _nodepool_plan_record_selection "PASS" "${NODEPOOL_PLAN_LABEL}；业务基准:${NODEPOOL_PLAN_BASELINE}；实际检查:${NODEPOOL_PLAN_EFFECTIVE}"
}

_nodepool_plan_try_menu_input() {
    local platform="$1" input="$2"
    case "$input" in
    1 | 2 | 3 | 4)
        select_predefined_nodepool_plan "$platform" "$input"
        ;;
    5)
        # 由调用方继续读取第二次自定义输入；2 仅表示该交互分支，不是错误。
        return 2
        ;;
    *)
        # 首层同时接受管理员直接输入的完整节点组规划，避免要求其先额外输入一次 5。
        set_custom_nodepool_plan "$platform" "$input"
        ;;
    esac
}

set_custom_nodepool_plan() {
    local platform="$1" raw="$2"
    _nodepool_plan_apply "$platform" "$raw" "管理员自定义" custom || return 1
    log_success "已选择业务规划：管理员自定义"
    log_info "  本云实际检查节点组：${NODEPOOL_PLAN_EFFECTIVE}"
    _log_nodepool_plan_platform_semantics "$platform"
    _nodepool_plan_record_selection "PASS" "管理员自定义；实际检查:${NODEPOOL_PLAN_EFFECTIVE}"
}

fallback_nodepool_plan() {
    local platform="$1" reason="$2"
    local fallback
    fallback=$(get_cloud_default_nodepools "$platform")
    NODEPOOL_PLAN_SELECTED=true
    NODEPOOL_PLAN_EFFECTIVE="$fallback"
    NODEPOOL_PLAN_BASELINE="$fallback"
    NODEPOOL_PLAN_LABEL="未选择业务规划（云厂商默认）"
    NODEPOOL_PLAN_SOURCE=fallback
    log_warning "节点组业务规划${reason}，回退云厂商默认节点组：${fallback:-无}"
    _nodepool_plan_record_selection "WARN" "${reason}；回退云厂商默认节点组:${fallback:-无}"
}

select_nodepool_business_plan() {
    local platform="$1" choice custom attempt=1 selection_rc
    _nodepool_plan_is_managed_platform "$platform" || return 0

    if [[ ! -t 0 ]]; then
        fallback_nodepool_plan "$platform" "检测到非交互执行环境"
        return 0
    fi

    log_info "请选择当前环境需满足的业务节点组规划："
    log_info "  1. Agent / 基础运营：reserved-4c32g od-4c32g"
    log_info "  2. 复杂运营 / 数据开发：reserved-8c32g od-8c32g"
    log_info "  3. Trino 云计算 / SR：reserved-32c128g spot-32c128g"
    log_info "  4. 基础服务 + 高开销服务：reserved-4c32g od-4c32g reserved-32c128g spot-32c128g"
    log_info "  5. 管理员自定义节点组"

    while [[ $attempt -le $NODEPOOL_PLAN_MAX_ATTEMPTS ]]; do
        if ! read -r -t "$NODEPOOL_PLAN_INPUT_TIMEOUT" -p "请输入选项 [1-5]，或直接输入自定义节点组（${NODEPOOL_PLAN_INPUT_TIMEOUT} 秒后回退默认规划）: " choice; then
            fallback_nodepool_plan "$platform" "交互输入超时"
            return 0
        fi
        if _nodepool_plan_try_menu_input "$platform" "$choice"; then
            return 0
        else
            selection_rc=$?
        fi
        if [[ $selection_rc -eq 2 ]]; then
            if ! read -r -t "$NODEPOOL_PLAN_INPUT_TIMEOUT" -p "请输入节点组（空格分隔，例如 reserved-8c32g od-8c32g）: " custom; then
                fallback_nodepool_plan "$platform" "自定义节点组输入超时"
                return 0
            fi
            if set_custom_nodepool_plan "$platform" "$custom"; then
                return 0
            fi
        fi
        log_error "输入无效。请输入选项1-5，或直接输入 reserved|od|on-demand|spot-\${CPU}c\${内存}g（剩余 $((NODEPOOL_PLAN_MAX_ATTEMPTS - attempt)) 次）"
        ((attempt++))
    done
    fallback_nodepool_plan "$platform" "连续${NODEPOOL_PLAN_MAX_ATTEMPTS}次输入无效"
}
# Pod探测就绪总超时(秒)。云资源扩容通常1~2分钟内完成,超过3分钟多半是
# 节点池异常或未打标签,不再傻等;另结合 Pod events 提前识别"无匹配节点池"。
POD_PROBE_TIMEOUT=180
# 最近一次存储探测 Pod 等待失败原因；供结果总览区分镜像前置失败与存储本身失败。
STORAGE_WAIT_REASON=""
# 探测Deployment名称前缀,用于统一清理(含EXIT trap兜底)
PROBE_PREFIX="np-probe"
# 节点组契约校验: 池实际 capacity 与池名声明规格的相对差值容差。
# 云厂商容器实例预留机制(系统组件/内核/kubelet 占用)导致 capacity 略小于标称规格,
# 例如 32Gi 规格实际 capacity 常为 ~31.2Gi(偏差约2.5%)。<=6% 视为正常预留, 不告警。
SPEC_TOLERANCE=0.06

# ==================== 混合部署网络错配探测配置 ====================
# 集群外置 MySQL(与业务云主机混合部署)探测: 从业务服务配置文件解析 datasource。
# 目的: 验证 Pod -> 集群内 MySQL 的 TCP 可达性, 以及 Pod -> MySQL 所在云主机的网络延迟,
# 提前暴露混合部署下安全组/路由错配(典型: Pod 网段未被云主机侧安全组放行)。
APP_CONFIG_FILE="/data/home/ta/base_server_ta/application.yml"
LEGACY_APP_CONFIG_FILE="/data/home/ta/data_etl_ta/application.yml"
# Pod -> 云主机延迟阈值(毫秒)。混合部署要求同 VPC 低延迟内网, >50ms 多为跨可用区/跨域错配。
HOST_LATENCY_THRESHOLD_MS=50
# 延迟采样次数(取均值, 削峰抖动)。TCP 握手计时近似 RTT(略高于 ICMP 但同量级)。
HOST_LATENCY_SAMPLES=5
# kubectl exec 是独立于容器内 curl 的流式连接，必须另设硬超时，避免Serverless exec通道异常时无限等待。
MYSQL_KUBECTL_EXEC_TIMEOUT="${MYSQL_KUBECTL_EXEC_TIMEOUT:-15}"
# Endpoint 出现后，kube-proxy/CNI 将 Service 规则同步至数据面的最长等待时间。
# Endpoint 就绪不代表 ClusterIP/NodePort 在每个节点上已立即可用。
SERVICE_DATA_PLANE_RETRY_TIMEOUT=30

# 端到端存储验证 PVC 请求容量。各云块存储有最小容量下限且不一:腾讯 CBS [10,32000]、
# 火山 ESSD/阿里 cloud_essd(默认PL1) 等下限 10~20 GiB; 请求过小(如 1Gi)会被云 API 拒
# (ProvisioningFailed: disk size is invalid / InvalidVolumeSize), 这是测试参数不合规、
# 非 CSI 故障。取 20Gi 可一次性越过全部云下限(阿里 PL1 的 20 是最高门槛); 盘随测试几分钟
# 即删, 瞬时计费可忽略。AWS gp3 下限仅 1Gi, 取 20 同样合规。
E2E_PVC_SIZE="20Gi"
# 临时PV先删PVC后由CSI异步回收；腾讯CBS等云盘回收可能超过60秒。
# 仅影响本轮临时PVC的等待，不改变业务StorageClass的Retain策略。
STORAGE_PV_RECLAIM_TIMEOUT="${STORAGE_PV_RECLAIM_TIMEOUT:-180}"

# 华为CCE文件存储的人工VPC ID兜底。正常情况下脚本从内置 csi-nas 的
# everest.io/share-access-to 自动读取；仅自动读取失败时使用本变量。
# 用法: HUAWEI_CCE_VPC_ID='<vpc-uuid>' bash k8sAvailCheck.sh
HUAWEI_CCE_VPC_ID="${HUAWEI_CCE_VPC_ID:-}"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color
BOLD='\033[1m'

# ==================== 横幅宽度工具 ====================
# 所有 ==== 章节横幅统一为固定总宽, 标题居中, 两侧 '=' 补齐, 解决横幅长短参差。
BANNER_WIDTH=100

# 计算字符串显示宽度: 中文/全角按2列, ASCII按1列。
# 纯字节实现, 不依赖 locale: UTF-8 续字节(0x80-0xBF)不增显示列,
# 每个 CJK(3字节=1主字节+2续字节)显示2列 => 显示宽 = 字节数 - 续字节数/2
_disp_width() {
    local s="$1" bytes cont
    bytes=$(printf '%s' "$s" | LC_ALL=C wc -c)
    cont=$(printf '%s' "$s" | LC_ALL=C tr -dc '\200-\277' | LC_ALL=C wc -c)
    echo $((bytes - cont / 2))
}

# 生成固定总宽(BANNER_WIDTH)的居中横幅串: 标题居中, 两侧用 '=' 补齐
_banner_line() {
    local title="$1" w pad left right
    w=$(_disp_width "$title")
    pad=$((BANNER_WIDTH - w))
    ((pad < 2)) && pad=2
    left=$((pad / 2))
    right=$((pad - left))
    printf '%s%s%s' \
        "$(printf '%*s' "$left" '' | tr ' ' '=')" \
        "$title" \
        "$(printf '%*s' "$right" '' | tr ' ' '=')"
}

# 生成整行(BANNER_WIDTH宽)的 '=' 分隔规则线
_banner_rule() {
    printf '%*s' "$BANNER_WIDTH" '' | tr ' ' '='
}

# 按显示宽度(CJK按2列)左对齐补空格到目标宽度, 用于表格列对齐
_pad_disp() {
    local s="$1" target="$2" w n
    w=$(_disp_width "$s")
    n=$((target - w))
    ((n < 0)) && n=0
    printf '%s%*s' "$s" "$n" ''
}

# ==================== 日志函数 ====================
log_info() {
    echo -e "$1" >&2
    echo "$(date '+%Y-%m-%d %H:%M:%S') [INFO] $1" >>"$LOG_FILE"
}

log_success() {
    echo -e "\e[32m\e[1m$1 \e[0m" >&2
    echo "$(date '+%Y-%m-%d %H:%M:%S') [SUCCESS] $1" >>"$LOG_FILE"
}

log_warning() {
    echo -e "\e[33m\e[1m$1 \e[0m" >&2
    echo "$(date '+%Y-%m-%d %H:%M:%S') [WARNING] $1" >>"$LOG_FILE"
}

log_error() {
    echo -e "\e[31m\e[1m$1 \e[0m" >&2
    echo "$(date '+%Y-%m-%d %H:%M:%S') [ERROR] $1" >>"$LOG_FILE"
}

log_step() {
    local line
    line=$(_banner_line "$1")
    echo -e "\n${BOLD}${line}${NC}" >&2
    echo "$line" >>"$LOG_FILE"
}

log_section() {
    echo -e "\n${BLUE}--- $1 ---${NC}" >&2
    echo "--- $1 ---" >>"$LOG_FILE"
}

# ==================== 测试物料/异常详情落盘 ====================
# 懒创建测试物料目录(首次用到时才建)。所有测试 yaml 与异常 describe 都落到此目录,
# 资源被回收后仍可凭此目录用 kubectl apply -f 复现问题。返回绝对路径目录。
_ensure_artifact_dir() {
    if [[ ! -d "$ARTIFACT_DIR" ]]; then
        mkdir -p "$ARTIFACT_DIR" 2>/dev/null
    fi
}

# 将失败检查的名称和详情单独保存，避免最终汇总截断排障线索。文件名仅使用安全字符，
# 详情保留在文件内容中而不参与路径构造。
write_failure_artifact() {
    local check_name="$1" detail="${2:-}" safe_name artifact
    _ensure_artifact_dir
    safe_name=$(printf '%s' "$check_name" | LC_ALL=C tr -cs 'A-Za-z0-9_.-' '_')
    safe_name="${safe_name#_}"
    safe_name="${safe_name%_}"
    [[ -n "$safe_name" ]] || safe_name="failure"
    artifact="${ARTIFACT_DIR}/failure_${safe_name}_${RUN_TS}_${RANDOM}.txt"
    {
        printf 'check=%s\n' "$check_name"
        printf 'detail=%s\n' "$detail"
    } >"$artifact"
    log_info "失败检查详情已保存至: $artifact"
}

# ==================== 检查结果登记表 ====================
# 全程不阻断: 每个检查项执行完调用 record_result 登记结果(不中途 exit),
# 脚本末尾由 print_summary 统一输出所有检查项的成功/失败总览。
# 状态取值: PASS(通过) / WARN(通过但有需关注项) / FAIL(未通过) / SKIP(跳过未执行)
RESULT_NAMES=()
RESULT_STATUS=()
RESULT_DETAIL=()
record_result() {
    RESULT_NAMES+=("$1")
    RESULT_STATUS+=("$2")
    RESULT_DETAIL+=("${3:-}")
    [[ "$2" == "FAIL" ]] && write_failure_artifact "$1" "${3:-}"
    # 结果登记不能把“非 FAIL”条件表达式的退出码(1)泄漏给调用者；
    # 调用方会据此判断业务操作是否成功，例如自定义节点组输入。
    return 0
}

# 脚本通常从 ta1 管理节点执行；若存在 license，company_name 即为大数据集群名。
# 该信息仅作为总览上下文，无法读取或解析时不影响检查结论。
get_cluster_name() {
    local license_file company_name license_glob="${TA_LICENSE_GLOB:-/data/app/.admin_manager_ta/*license}"
    license_file=$(compgen -G "$license_glob" 2>/dev/null | LC_ALL=C sort | head -1)
    [[ -n "$license_file" && -f "$license_file" && -r "$license_file" ]] || return 1
    command -v jq >/dev/null 2>&1 || return 1

    company_name=$(jq -r 'if (.company_name | type) == "string" then .company_name else empty end' "$license_file" 2>/dev/null) || return 1
    [[ "$company_name" != null && "$company_name" =~ [^[:space:]] ]] || return 1
    # 总览字段必须保持单行，避免异常license内容破坏后续结果展示。
    [[ "$company_name" != *$'\n'* && "$company_name" != *$'\r'* ]] || return 1
    printf '%s\n' "$company_name"
}

print_cluster_name_summary() {
    local maxw="${1:-0}" cluster_name padded
    if cluster_name=$(get_cluster_name); then
        padded=$(_pad_disp "集群名称" "$maxw")
        log_info "  [ 信息 ] ${padded} —— ${cluster_name}"
    fi
}

# 打印最终汇总总览(彩色), 并统计 PASS/WARN/FAIL/IMPORTANT/SKIP 数量
print_summary() {
    log_step "检查结果总览"
    local pass=0 warn=0 fail=0 important=0 skip=0
    local i

    # 先求所有检查项名的最大显示宽度, 供右补空格对齐 '——' 详情列
    local maxw w
    maxw=$(_disp_width "集群名称")
    for i in "${!RESULT_NAMES[@]}"; do
        w=$(_disp_width "${RESULT_NAMES[$i]}")
        ((w > maxw)) && maxw=$w
    done

    # 集群名称是总览上下文，不属于检查项，也不参与结果统计。
    print_cluster_name_summary "$maxw"

    for i in "${!RESULT_NAMES[@]}"; do
        local name="${RESULT_NAMES[$i]}"
        local st="${RESULT_STATUS[$i]}"
        local detail="${RESULT_DETAIL[$i]}"
        local tag color
        case "$st" in
        PASS)
            tag="[ 通过 ]"
            color="$GREEN"
            ((pass++))
            ;;
        WARN)
            tag="[ 关注 ]"
            color="$YELLOW"
            ((warn++))
            ;;
        FAIL)
            tag="[ 失败 ]"
            color="$RED"
            ((fail++))
            ;;
        IMPORTANT)
            # 重要后续动作项(如 iptables 持久化): 红色高亮, 不计入检查项总数, 不影响交付判定
            tag="[ 重要提醒 ]"
            color="$RED"
            ((important++))
            ;;
        *)
            tag="[ 跳过 ]"
            color="$BLUE"
            ((skip++))
            st="SKIP"
            ;;
        esac
        # 检查项名右补空格至 maxw 显示宽, 使各行 '——' 起始列对齐
        local nw
        nw=$(_disp_width "$name")
        local padded="${name}$(printf '%*s' $((maxw - nw)) '')"
        local line="  ${tag} ${padded}"
        [[ -n "$detail" ]] && line="${line} —— ${detail}"
        echo -e "${color}${BOLD}${line}${NC}" >&2
        echo "${tag} ${name}${detail:+ —— $detail}" >>"$LOG_FILE"
    done

    echo "" >&2
    # [重要提醒]项不计入检查项总数(它是后续动作项, 非检查项), 总数与检查计划对齐
    local total=$((${#RESULT_NAMES[@]} - important))
    local stat="共 ${total} 项: 通过 ${pass} / 失败 ${fail} / 关注 ${warn} / 跳过 ${skip}"
    echo "${stat}" >>"$LOG_FILE"
    local important_note=""
    [[ $important -gt 0 ]] && important_note=" 另有[重要提醒]项需关注执行！"
    if [[ $fail -gt 0 ]]; then
        log_error "${stat}。存在失败检查项，请按上述[失败]条目排查处理！${important_note}"
    elif [[ $warn -gt 0 ]]; then
        log_warning "${stat}。全部检查项均无致命失败，但有[关注]项建议跟进。${important_note}"
    elif [[ $important -gt 0 ]]; then
        log_warning "${stat}。全部检查项通过。${important_note}"
    else
        log_success "${stat}。全部检查项通过。"
    fi
}

# ==================== 工具函数 ====================
# 将K8S quantity字符串转为人类可读格式
# K8S标准单位: Ki, Mi, Gi, Ti, Pi, Ei (都是1024进制)
# 纯大数字(>1000000)按字节处理
format_resource() {
    local val="$1"
    if [[ -z "$val" ]]; then
        echo "0"
        return
    fi

    # 提取数字部分和单位后缀
    local num="${val//[A-Za-z]/}"
    local suffix="${val//[0-9]/}"

    # 无后缀: 判断是字节还是CPU核心
    if [[ -z "$suffix" ]]; then
        if [[ "$num" =~ ^[0-9]+$ ]]; then
            if [[ $num -gt 1000000 ]]; then
                # 大于100万，当作字节处理
                awk "BEGIN {printf \"%.1fGi\", $num/1024/1024/1024}"
            else
                # 小数，当作CPU核心数
                echo "${num}"
            fi
        else
            echo "${num}"
        fi
        return
    fi

    # CPU毫核: 3920m -> 3.9C
    if [[ "$suffix" == "m" ]]; then
        awk "BEGIN {printf \"%.1fC\", $num/1000}"
        return
    fi

    # 存储单位转换 (K8S使用1024进制: Ki=1024bytes, Mi=1024Ki, etc.)
    case "$suffix" in
    Ki) # Kibibytes: 1 Ki = 1024 bytes = 1/1048576 Gi
        awk "BEGIN {printf \"%.1fGi\", $num/1024/1024}"
        ;;
    Mi) # Mebibytes: 1 Mi = 1024 Ki = 1/1024 Gi
        awk "BEGIN {printf \"%.1fGi\", $num/1024}"
        ;;
    Gi) # Gibibytes: 1 Gi = 1024 Mi
        awk "BEGIN {printf \"%.1fGi\", $num}"
        ;;
    Ti) # Tebibytes: 1 Ti = 1024 Gi
        awk "BEGIN {printf \"%.1fTi\", $num}"
        ;;
    Pi) # Pebibytes: 1 Pi = 1024 Ti
        awk "BEGIN {printf \"%.1fPi\", $num}"
        ;;
    Ei) # Exbibytes: 1 Ei = 1024 Pi
        awk "BEGIN {printf \"%.1fEi\", $num}"
        ;;
    k)
        # 虚拟节点CPU: 1920k -> 1920C (k=1000millicores)
        awk "BEGIN {printf \"%.0fC\", $num}"
        ;;
    *)
        echo "${num}${suffix}"
        ;;
    esac
}

# 火山 VKE 的 memory Quantity 可能以 milli-byte 返回（例如 29258405314600m）。
# 该兼容只用于火山云内存展示；其他云和其他资源继续保持通用格式化行为。
format_memory_for_platform() {
    local platform="$1"
    local value="$2"
    if [[ "$platform" == *volc* && "$value" =~ ^[0-9]+m$ ]]; then
        local milli_bytes="${value%m}"
        awk "BEGIN {printf \"%.1fGi\", $milli_bytes/1000/1024/1024/1024}"
        return
    fi
    format_resource "$value"
}

# 将CPU值转为可读格式
format_cpu() {
    local cpu="$1"
    if [[ -z "$cpu" ]]; then
        echo "0"
        return
    fi

    local num="${cpu//[A-Za-z]/}"
    local suffix="${cpu//[0-9]/}"

    # 毫核: 3920m -> 3.9C
    if [[ "$suffix" == "m" ]]; then
        awk "BEGIN {printf \"%.1fC\", $num/1000}"
        return
    fi

    # 虚拟节点CPU: 1920k -> 1920C
    if [[ "$suffix" == "k" ]]; then
        echo "${num}C"
        return
    fi

    # 整数核心数
    echo "${cpu}C"
}

# ==================== 通用检查函数 ====================
SYS_USER=root
CURRENT_USER=$(whoami)
checkUser() {
    if [ "${CURRENT_USER}" != "$SYS_USER" ]; then
        log_error "请使用${SYS_USER}用户执行脚本，当前执行用户为${CURRENT_USER}"
        exit 1
    fi
}

# 返回项目已批准的kubectl精确补丁版本。参数为服务端gitVersion；
# 空值表示未安装kubectl或无法读取Server Version，回退默认v1.36.0。
select_kubectl_target_release() {
    local server_git_version="${1:-}"
    case "$server_git_version" in
    "") printf '%s\n' "$KUBECTL_DEFAULT_RELEASE" ;;
    v1.34.* | v1.34) printf '%s\n' 'v1.34.0' ;;
    v1.36.* | v1.36) printf '%s\n' 'v1.36.0' ;;
    *) return 1 ;;
    esac
}

kubectl_downloaded_version_matches() {
    local target_release="$1" downloaded_version="$2"
    [[ "$downloaded_version" == "$target_release" ]]
}

verify_kubectl_sha256() {
    local download_dir="$1"
    local expected_sha
    expected_sha="$(tr -d '[:space:]' <"${download_dir}/kubectl.sha256")"
    if [[ ! "$expected_sha" =~ ^[0-9a-fA-F]{64}$ ]]; then
        return 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$download_dir" && printf '%s  kubectl\n' "$expected_sha" | sha256sum -c - >/dev/null)
    else
        (cd "$download_dir" && printf '%s  kubectl\n' "$expected_sha" | shasum -a 256 -c - >/dev/null)
    fi
}

# ==================== kubectl检查 ====================
install_kubectl() {
    log_step "kubectl检查"

    ARCH=$(uname -m)
    case $ARCH in
    x86_64)
        TARGET_ARCH="amd64"
        ;;
    aarch64)
        TARGET_ARCH="arm64"
        ;;
    *)
        log_error "不支持的架构: $ARCH"
        exit 1
        ;;
    esac

    local server_version_json=""
    local server_git_version=""
    local installed_full=""
    local installed_major=""
    local installed_minor=""
    if command -v kubectl >/dev/null 2>&1; then
        installed_full="$(kubectl version --client -o json 2>/dev/null | grep -m1 -oE '"gitVersion"[[:space:]]*:[[:space:]]*"[^"]+"' | grep -oE 'v[0-9][^"]*' || true)"
        server_version_json="$(kubectl version -o json --request-timeout=10s 2>/dev/null || true)"
        if [[ "$server_version_json" == *'"serverVersion"'* ]]; then
            server_git_version="$(printf '%s\n' "$server_version_json" | grep -oE '"gitVersion"[[:space:]]*:[[:space:]]*"[^"]+"' | tail -1 | grep -oE 'v[0-9][^"]*' || true)"
        fi
        log_info "检测到已安装kubectl，版本: ${installed_full:-无法解析}"
    else
        log_info "未检测到kubectl，无法读取Server Version"
    fi

    local target_release
    if ! target_release="$(select_kubectl_target_release "$server_git_version")"; then
        log_error "已读取集群服务端版本 ${server_git_version}，但仓库尚未维护对应minor的kubectl物料；为避免客户端与服务端版本错配，本次阻断"
        exit 1
    fi
    [[ -z "$server_git_version" ]] && log_warning "无法读取Server Version，按默认策略选择 ${target_release}"

    K8S_VERSION="${target_release#v}"
    K8S_VERSION="${K8S_VERSION%.*}"
    K8S_MAJOR_VERSION="${K8S_VERSION%%.*}"
    K8S_MINOR_VERSION="${K8S_VERSION##*.}"
    installed_major="${installed_full#v}"
    installed_major="${installed_major%%.*}"
    installed_minor="${installed_full#v*.}"
    installed_minor="${installed_minor%%.*}"

    log_info "Server Version: ${server_git_version:-不可读}"
    log_info "目标kubectl: ${target_release} (Major=${K8S_MAJOR_VERSION}, Minor=${K8S_MINOR_VERSION})"
    if [[ "$installed_major" == "$K8S_MAJOR_VERSION" && "$installed_minor" == "$K8S_MINOR_VERSION" ]]; then
        log_success "kubectl版本($installed_major.$installed_minor)已匹配Server minor(${K8S_VERSION})，无需重新安装"
        return 0
    fi

    local kubectl_url="${KUBECTL_OSS_RELEASE_BASE}/${target_release}/bin/linux/${TARGET_ARCH}/kubectl"
    local checksum_url="${kubectl_url}.sha256"
    log_info "架构: $ARCH -> ${TARGET_ARCH}, 下载地址: $kubectl_url"

    local download_dir
    download_dir="$(mktemp -d /tmp/kubectl-install.XXXXXX)" || exit 1
    if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 300 -o "${download_dir}/kubectl" "$kubectl_url"; then
        log_error "kubectl下载失败，未改动当前kubectl；请检查OSS链接或参考K8S官方文档"
        return 1
    fi
    if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 -o "${download_dir}/kubectl.sha256" "$checksum_url" ||
       ! verify_kubectl_sha256 "$download_dir"; then
        log_error "kubectl SHA256校验失败，未改动当前kubectl"
        return 1
    fi
    chmod +x "${download_dir}/kubectl"

    local downloaded_version
    downloaded_version="$(${download_dir}/kubectl version --client -o json 2>/dev/null | grep -m1 -oE '"gitVersion"[[:space:]]*:[[:space:]]*"[^"]+"' | grep -oE 'v[0-9][^"]*' || true)"
    if ! kubectl_downloaded_version_matches "$target_release" "$downloaded_version"; then
        log_error "kubectl二进制版本回读不符：期望 ${target_release}，实际 ${downloaded_version:-无法解析}；未改动当前kubectl"
        return 1
    fi

    local backup_file=""
    if [[ -f /usr/local/bin/kubectl ]]; then
        backup_file="/usr/local/bin/kubectl_bak_$(date +%Y%m%d_%H%M%S)"
        cp -p /usr/local/bin/kubectl "$backup_file"
        log_info "已备份原 /usr/local/bin/kubectl 至: ${backup_file}"
    fi
    install -m 0755 "${download_dir}/kubectl" /usr/local/bin/kubectl
    hash -r
    log_success "kubectl安装完成, 版本: $(kubectl version --client -o json 2>/dev/null | grep -m1 -oE '"gitVersion"[[:space:]]*:[[:space:]]*"[^"]+"' | grep -oE 'v[0-9][^"]*')"
}

test_k8s_connection() {
    log_step "K8S集群连通性检查"
    if [[ -z "${KUBECONFIG}" ]] || [[ ! -f "${KUBECONFIG}" ]]; then
        log_error "未找到KUBECONFIG文件，请参考SOP配置K8S访问凭证"
        log_info "若目标是AWS EKS：请先确认已使用build_eks_v1.36.sh完成集群创建，并完成AWS密钥授权及 aws eks update-kubeconfig 后重试；本脚本不会自动创建EKS"
        exit 1
    fi
    if ! kubectl cluster-info &>/dev/null; then
        log_error "无法连接到Kubernetes集群，请检查配置"
        log_info "若目标是AWS EKS：请确认EKS已创建、AWS凭证有访问权限，并重新执行 aws eks update-kubeconfig 后重试"
        exit 1
    fi
    log_success "K8S集群连接正常"
    # kubectl version --short 在 v1.28+ 已移除，改用 -o json (全版本稳定支持，无需jq)
    local version_json=$(kubectl version -o json 2>/dev/null)
    local client_ver=$(echo "$version_json" | grep -m1 -oE '"gitVersion": *"[^"]+"' | head -1 | grep -oE 'v[0-9][^"]*')
    local server_ver=$(echo "$version_json" | grep -oE '"gitVersion": *"[^"]+"' | tail -1 | grep -oE 'v[0-9][^"]*')
    log_info "kubectl客户端版本: ${client_ver:-未知}, 集群服务端版本: ${server_ver:-未知}"
}

ensure_namespace() {
    if ! kubectl get namespace "$NAMESPACE" &>/dev/null; then
        kubectl create namespace "$NAMESPACE" >/dev/null
        log_info "创建命名空间: $NAMESPACE"
    fi
}

# ==================== 节点快照与节点池自动发现 ====================
# 超大集群中逐节点执行kubectl get node会把一次逻辑检查放大为数百次API请求。
# 节点池探测完成后首次进入节点检查时，只读取一次Nodes列表并规范化到内存；
# 池内一致性与节点组契约共用同一事实快照，确保结论来自同一时刻且不重复访问API。
NODE_SNAPSHOT_READY=false
NODE_SNAPSHOT_FILE=""
NODE_SNAPSHOT_CAPTURE_SECONDS=0
NODE_SNAPSHOT_API_CALLS=0
NODE_SNAPSHOT_NAMES=()

if ((BASH_VERSINFO[0] >= 4)); then
    eval 'declare -A NODE_SNAPSHOT_NODEPOOL=()
declare -A NODE_SNAPSHOT_CAPACITY_CPU=()
declare -A NODE_SNAPSHOT_CAPACITY_MEMORY=()
declare -A NODE_SNAPSHOT_CAPACITY_DISK=()
declare -A NODE_SNAPSHOT_ALLOCATABLE_CPU=()
declare -A NODE_SNAPSHOT_ALLOCATABLE_MEMORY=()
declare -A NODE_SNAPSHOT_ALLOCATABLE_DISK=()
declare -A NODE_SNAPSHOT_TE_LABELS=()
declare -A NODE_SNAPSHOT_TE_TAINTS=()
declare -A NODE_SNAPSHOT_BILLING_LABEL=()
declare -A NODE_SNAPSHOT_BILLING_TAINT_VALUE=()
declare -A NODE_SNAPSHOT_BILLING_TAINT_EFFECT=()
declare -A NODE_SNAPSHOT_READY_STATUS=()
declare -A NODE_SNAPSHOT_UNSCHEDULABLE=()
declare -A NODE_SNAPSHOT_ARCH=()
declare -A NODE_SNAPSHOT_IS_VIRTUAL=()'
fi

init_node_snapshot_maps() {
    # 生产K8S执行机统一使用Linux Bash>=4；延迟声明避免未进入节点阶段的
    # 专项入口在加载函数库时产生无意义副作用。
    if ((BASH_VERSINFO[0] < 4)); then
        log_error "节点快照优化要求Linux Bash>=4，当前版本=${BASH_VERSION}"
        return 1
    fi
    return 0
}

refresh_node_snapshot() {
    local started_at tmp_file name nodepool cap_cpu cap_mem cap_disk alloc_cpu alloc_mem alloc_disk
    local te_labels te_taints billing_label billing_taint_value billing_taint_effect ready_status unschedulable arch is_virtual

    started_at=$(date +%s)
    init_node_snapshot_maps || return 1
    _ensure_artifact_dir
    NODE_SNAPSHOT_FILE="${ARTIFACT_DIR}/nodes-snapshot.json"
    tmp_file="${NODE_SNAPSHOT_FILE}.tmp.$$"

    NODE_SNAPSHOT_READY=false
    NODE_SNAPSHOT_API_CALLS=1
    NODE_SNAPSHOT_NAMES=()
    NODE_SNAPSHOT_NODEPOOL=()
    NODE_SNAPSHOT_CAPACITY_CPU=()
    NODE_SNAPSHOT_CAPACITY_MEMORY=()
    NODE_SNAPSHOT_CAPACITY_DISK=()
    NODE_SNAPSHOT_ALLOCATABLE_CPU=()
    NODE_SNAPSHOT_ALLOCATABLE_MEMORY=()
    NODE_SNAPSHOT_ALLOCATABLE_DISK=()
    NODE_SNAPSHOT_TE_LABELS=()
    NODE_SNAPSHOT_TE_TAINTS=()
    NODE_SNAPSHOT_BILLING_LABEL=()
    NODE_SNAPSHOT_BILLING_TAINT_VALUE=()
    NODE_SNAPSHOT_BILLING_TAINT_EFFECT=()
    NODE_SNAPSHOT_READY_STATUS=()
    NODE_SNAPSHOT_UNSCHEDULABLE=()
    NODE_SNAPSHOT_ARCH=()
    NODE_SNAPSHOT_IS_VIRTUAL=()

    if ! kubectl get nodes -o json >"$tmp_file"; then
        rm -f -- "$tmp_file"
        log_error "无法读取Nodes列表，节点池配置与契约检查不能继续"
        return 1
    fi
    if ! jq -e '.items | type == "array"' "$tmp_file" >/dev/null 2>&1; then
        rm -f -- "$tmp_file"
        log_error "Nodes API返回内容不是合法items数组，拒绝基于不完整数据继续检查"
        return 1
    fi
    mv -f -- "$tmp_file" "$NODE_SNAPSHOT_FILE"

    while IFS=$'\t' read -r name nodepool cap_cpu cap_mem cap_disk alloc_cpu alloc_mem alloc_disk te_labels te_taints billing_label billing_taint_value billing_taint_effect ready_status unschedulable arch is_virtual; do
        [[ -n "$name" ]] || continue
        [[ "$nodepool" == "__K8S_EMPTY__" ]] && nodepool=""
        [[ "$cap_cpu" == "__K8S_EMPTY__" ]] && cap_cpu=""
        [[ "$cap_mem" == "__K8S_EMPTY__" ]] && cap_mem=""
        [[ "$cap_disk" == "__K8S_EMPTY__" ]] && cap_disk=""
        [[ "$alloc_cpu" == "__K8S_EMPTY__" ]] && alloc_cpu=""
        [[ "$alloc_mem" == "__K8S_EMPTY__" ]] && alloc_mem=""
        [[ "$alloc_disk" == "__K8S_EMPTY__" ]] && alloc_disk=""
        [[ "$te_labels" == "__K8S_EMPTY__" ]] && te_labels=""
        [[ "$te_taints" == "__K8S_EMPTY__" ]] && te_taints=""
        [[ "$billing_label" == "__K8S_EMPTY__" ]] && billing_label=""
        [[ "$billing_taint_value" == "__K8S_EMPTY__" ]] && billing_taint_value=""
        [[ "$billing_taint_effect" == "__K8S_EMPTY__" ]] && billing_taint_effect=""
        [[ "$arch" == "__K8S_EMPTY__" ]] && arch=""
        NODE_SNAPSHOT_NAMES+=("$name")
        NODE_SNAPSHOT_NODEPOOL["$name"]="$nodepool"
        NODE_SNAPSHOT_CAPACITY_CPU["$name"]="$cap_cpu"
        NODE_SNAPSHOT_CAPACITY_MEMORY["$name"]="$cap_mem"
        NODE_SNAPSHOT_CAPACITY_DISK["$name"]="$cap_disk"
        NODE_SNAPSHOT_ALLOCATABLE_CPU["$name"]="$alloc_cpu"
        NODE_SNAPSHOT_ALLOCATABLE_MEMORY["$name"]="$alloc_mem"
        NODE_SNAPSHOT_ALLOCATABLE_DISK["$name"]="$alloc_disk"
        NODE_SNAPSHOT_TE_LABELS["$name"]="$te_labels"
        NODE_SNAPSHOT_TE_TAINTS["$name"]="$te_taints"
        NODE_SNAPSHOT_BILLING_LABEL["$name"]="$billing_label"
        NODE_SNAPSHOT_BILLING_TAINT_VALUE["$name"]="$billing_taint_value"
        NODE_SNAPSHOT_BILLING_TAINT_EFFECT["$name"]="$billing_taint_effect"
        NODE_SNAPSHOT_READY_STATUS["$name"]="$ready_status"
        NODE_SNAPSHOT_UNSCHEDULABLE["$name"]="$unschedulable"
        NODE_SNAPSHOT_ARCH["$name"]="$arch"
        NODE_SNAPSHOT_IS_VIRTUAL["$name"]="$is_virtual"
    done < <(jq -r '
        def nz: if . == null or . == "" then "__K8S_EMPTY__" else . end;
        .items[] |
        [
          ((.metadata.name // "") | nz),
          ((.metadata.labels["node.k8s.te/nodepool-name"] // "") | nz),
          ((.status.capacity.cpu // "") | nz),
          ((.status.capacity.memory // "") | nz),
          ((.status.capacity["ephemeral-storage"] // "") | nz),
          ((.status.allocatable.cpu // "") | nz),
          ((.status.allocatable.memory // "") | nz),
          ((.status.allocatable["ephemeral-storage"] // "") | nz),
          (([(.metadata.labels // {}) | to_entries[] | select(.key | startswith("node.k8s.te/")) | "\(.key)=\(.value)"] | sort | join(",")) | nz),
          (([.spec.taints[]? | select(.key | startswith("node.k8s.te/")) | "\(.key)=\(.value // ""):\(.effect // "")"] | sort | join(",")) | nz),
          ((.metadata.labels["node.k8s.te/billing-mode"] // "") | nz),
          (([.spec.taints[]? | select(.key == "node.k8s.te/billing-mode")][0].value // "") | nz),
          (([.spec.taints[]? | select(.key == "node.k8s.te/billing-mode")][0].effect // "") | nz),
          ([.status.conditions[]? | select(.type == "Ready")][-1].status // "Unknown"),
          ((.spec.unschedulable // false) | tostring),
          ((.metadata.labels["kubernetes.io/arch"] // "") | nz),
          ((
            ((.metadata.labels["node.kubernetes.io/instance-type"] // "") == "eklet") or
            ([(.metadata.labels // {}) | keys[] | select(startswith("eks.tke.cloud.tencent.com/"))] | length > 0) or
            (
              ((.metadata.labels.type // "") == "virtual-kubelet") and
              ([(.metadata.labels // {}) | keys[] | select(
                startswith("alibabacloud.com/") or
                startswith("service.alibabacloud.com/") or
                startswith("vk.alpha.alibabacloud.com/")
              )] | length > 0)
            )
          ) | tostring)
        ] | @tsv
    ' "$NODE_SNAPSHOT_FILE")

    if [[ ${#NODE_SNAPSHOT_NAMES[@]} -eq 0 ]]; then
        log_error "Nodes快照中没有节点，无法执行节点池配置与契约检查"
        return 1
    fi
    NODE_SNAPSHOT_CAPTURE_SECONDS=$(( $(date +%s) - started_at ))
    NODE_SNAPSHOT_READY=true
    log_info "节点快照采集完成: 节点=${#NODE_SNAPSHOT_NAMES[@]}, Kubernetes API调用=${NODE_SNAPSHOT_API_CALLS}, 耗时=${NODE_SNAPSHOT_CAPTURE_SECONDS}s"
    log_info "节点快照证据: ${NODE_SNAPSHOT_FILE}"
    return 0
}

ensure_node_snapshot() {
    [[ "$NODE_SNAPSHOT_READY" == true ]] && return 0
    refresh_node_snapshot
}

get_snapshot_standard_node_names() {
    local node
    for node in "${NODE_SNAPSHOT_NAMES[@]}"; do
        [[ "${NODE_SNAPSHOT_IS_VIRTUAL[$node]:-false}" == "true" ]] || printf '%s\n' "$node"
    done
}

# 功能：
#   1. 发现K8S内所有节点，按 node.k8s.te/nodepool-name 标签归类
#   2. 先进行详细检测(规格/标签/污点一致性)
#   3. 再统一打印节点池汇总信息
discover_and_check_nodes() {
    log_step "节点池与节点配置检查"
    local platform="$1"
    local stage_started_at=$(date +%s)

    ensure_node_snapshot || return 1

    local all_node_names
    all_node_names=$(get_snapshot_standard_node_names)
    if [[ -z "$all_node_names" ]]; then
        log_error "未获取到任何节点，请确认集群是否已添加节点"
        return 1
    fi

    local total_nodes=$(printf '%s\n' "$all_node_names" | grep -c .)

    # 按nodepool-name标签归类
    declare -A pool_nodes_map
    for node in $all_node_names; do
        local nodepool_name="${NODE_SNAPSHOT_NODEPOOL[$node]:-}"
        if [[ -z "$nodepool_name" ]]; then
            nodepool_name="<未打nodepool标签>"
        fi
        pool_nodes_map["$nodepool_name"]="${pool_nodes_map[$nodepool_name]:-} $node"
    done

    # -------- 仅当存在异常时才打印详情 --------
    local has_issues=false

    for pool_name in "${!pool_nodes_map[@]}"; do
        local nodes_in_pool="${pool_nodes_map[$pool_name]}"
        local first_node=$(echo $nodes_in_pool | awk '{print $1}')
        local node_count=$(echo $nodes_in_pool | tr ' ' '\n' | grep -c .)

        # -- 规格一致性检测（内存和磁盘允许1%容差，同规格节点内核上报值可能有微小差异） --
        local prev_cpu=""
        local prev_mem=""
        local prev_disk=""
        local spec_homo=true
        for node in $nodes_in_pool; do
            local cpu="${NODE_SNAPSHOT_CAPACITY_CPU[$node]:-}"
            local mem="${NODE_SNAPSHOT_CAPACITY_MEMORY[$node]:-}"
            local sys_disk="${NODE_SNAPSHOT_CAPACITY_DISK[$node]:-}"
            if [[ -n "$prev_cpu" ]]; then
                if [[ "$cpu" != "$prev_cpu" ]]; then
                    spec_homo=false
                fi
                local mem_num="${mem//[A-Za-z]/}"
                local prev_mem_num="${prev_mem//[A-Za-z]/}"
                if [[ -n "$mem_num" && -n "$prev_mem_num" && "$mem_num" -gt 0 ]]; then
                    local mem_diff=$(awk "BEGIN {d=($mem_num-$prev_mem_num)/$prev_mem_num; print (d<0?-d:d)}")
                    if awk "BEGIN {exit !($mem_diff > 0.01)}"; then
                        spec_homo=false
                    fi
                elif [[ "$mem" != "$prev_mem" ]]; then
                    spec_homo=false
                fi
                local disk_num="${sys_disk//[A-Za-z]/}"
                local prev_disk_num="${prev_disk//[A-Za-z]/}"
                if [[ -n "$disk_num" && -n "$prev_disk_num" && "$disk_num" -gt 0 ]]; then
                    local disk_diff=$(awk "BEGIN {d=($disk_num-$prev_disk_num)/$prev_disk_num; print (d<0?-d:d)}")
                    if awk "BEGIN {exit !($disk_diff > 0.01)}"; then
                        spec_homo=false
                    fi
                elif [[ "$sys_disk" != "$prev_disk" ]]; then
                    spec_homo=false
                fi
            fi
            prev_cpu="$cpu"
            prev_mem="$mem"
            prev_disk="$sys_disk"
        done

        # -- 标签一致性检测 --
        local te_labels_base="${NODE_SNAPSHOT_TE_LABELS[$first_node]:-}"
        local label_homo=true
        if [[ -n "$te_labels_base" ]]; then
            for node in $nodes_in_pool; do
                local node_te_labels="${NODE_SNAPSHOT_TE_LABELS[$node]:-}"
                if [[ "$node_te_labels" != "$te_labels_base" ]]; then
                    label_homo=false
                fi
            done
        fi

        # -- 污点一致性检测 --
        local te_taints_base="${NODE_SNAPSHOT_TE_TAINTS[$first_node]:-}"
        local taint_homo=true
        if [[ -n "$te_taints_base" ]]; then
            for node in $nodes_in_pool; do
                local node_te_taints="${NODE_SNAPSHOT_TE_TAINTS[$node]:-}"
                if [[ "$node_te_taints" != "$te_taints_base" ]]; then
                    taint_homo=false
                fi
            done
        fi

        # 仅当存在不一致时打印详情
        if ! $spec_homo || ! $label_homo || ! $taint_homo; then
            has_issues=true
            echo ""
            echo -e "  ${YELLOW}! 发现节点池[$pool_name]配置不一致${NC}"
            echo "  ! 发现节点池[$pool_name]配置不一致" >>${LOG_FILE}

            if ! $spec_homo; then
                echo -e "    ${YELLOW}  规格不一致:${NC}"
                echo "    规格不一致:" >>${LOG_FILE}
                for node in $nodes_in_pool; do
                    local cpu="${NODE_SNAPSHOT_CAPACITY_CPU[$node]:-}"
                    local mem="${NODE_SNAPSHOT_CAPACITY_MEMORY[$node]:-}"
                    local sys_disk="${NODE_SNAPSHOT_CAPACITY_DISK[$node]:-}"
                    echo -e "    ${YELLOW}    - $node: CPU=$(format_cpu $cpu) / 内存=$(format_memory_for_platform "$platform" "$mem") / 磁盘空间=$(format_resource $sys_disk)${NC}"
                    echo "    - $node: CPU=$(format_cpu $cpu) / 内存=$(format_memory_for_platform "$platform" "$mem") / 磁盘空间=$(format_resource $sys_disk)" >>${LOG_FILE}
                done
            fi

            if ! $label_homo; then
                echo -e "    ${YELLOW}  标签不一致:${NC}"
                echo "    标签不一致:" >>${LOG_FILE}
                for node in $nodes_in_pool; do
                    local node_te_labels="${NODE_SNAPSHOT_TE_LABELS[$node]:-}"
                    [[ -z "$node_te_labels" ]] && node_te_labels="无"
                    echo -e "    ${YELLOW}    - $node: ${node_te_labels}${NC}"
                    echo "    - $node: ${node_te_labels}" >>${LOG_FILE}
                done
            fi

            if ! $taint_homo; then
                echo -e "    ${YELLOW}  污点不一致:${NC}"
                echo "    污点不一致:" >>${LOG_FILE}
                for node in $nodes_in_pool; do
                    local node_te_taints="${NODE_SNAPSHOT_TE_TAINTS[$node]:-}"
                    [[ -z "$node_te_taints" ]] && node_te_taints="无"
                    echo -e "    ${YELLOW}    - $node: ${node_te_taints}${NC}"
                    echo "    - $node: ${node_te_taints}" >>${LOG_FILE}
                done
            fi
        fi
    done

    if $has_issues; then
        log_warning "节点池检测完成，部分节点池内存在配置不一致，请查看上述详情"
    fi

    # -------- 节点池汇总 (属性为列的对齐表, 标签/污点多值多行堆叠) --------
    echo "" >&2
    echo -e "  ${BOLD}节点池汇总${NC}" >&2
    echo "" >>${LOG_FILE}
    echo "==================== 节点池汇总 ====================" >>${LOG_FILE}

    # 列定义
    local cols=("节点池名" "节点数" "CPU" "内存" "磁盘空间" "可分配CPU" "可分配内存" "可分配磁盘" "标签" "污点")
    local ncol=${#cols[@]}
    local gap="  "
    local SEP=$'\x1f' # 单元格分隔符(不可见字符, 避免与内容冲突)

    # 收集所有展开行(每池占 max(标签数,污点数) 行), 同时求每列最大显示宽
    local table_rows=()
    local colw=()
    local c
    for ((c = 0; c < ncol; c++)); do colw[c]=$(_disp_width "${cols[c]}"); done

    local pool_count=0
    for pool_name in "${!pool_nodes_map[@]}"; do
        ((pool_count++))
        local nodes_in_pool="${pool_nodes_map[$pool_name]}"
        local first_node=$(echo $nodes_in_pool | awk '{print $1}')
        local node_count=$(echo $nodes_in_pool | tr ' ' '\n' | grep -c .)

        local cpu="${NODE_SNAPSHOT_CAPACITY_CPU[$first_node]:-}"
        local mem="${NODE_SNAPSHOT_CAPACITY_MEMORY[$first_node]:-}"
        local sys_disk="${NODE_SNAPSHOT_CAPACITY_DISK[$first_node]:-}"
        local alloc_cpu="${NODE_SNAPSHOT_ALLOCATABLE_CPU[$first_node]:-}"
        local alloc_mem="${NODE_SNAPSHOT_ALLOCATABLE_MEMORY[$first_node]:-}"
        local alloc_disk="${NODE_SNAPSHOT_ALLOCATABLE_DISK[$first_node]:-}"

        # 标签/污点: 保留完整键名作为可审计证据, 各值为数组(多值多行堆叠)
        local labels_raw="${NODE_SNAPSHOT_TE_LABELS[$first_node]:-}"
        labels_raw="${labels_raw//,/$'\n'}"
        local taints_raw="${NODE_SNAPSHOT_TE_TAINTS[$first_node]:-}"
        taints_raw="${taints_raw//,/$'\n'}"
        local label_arr=() taint_arr=()
        local l
        while IFS= read -r l; do [[ -n "$l" ]] && label_arr+=("$l"); done <<<"$labels_raw"
        while IFS= read -r l; do [[ -n "$l" ]] && taint_arr+=("$l"); done <<<"$taints_raw"
        [[ ${#label_arr[@]} -eq 0 ]] && label_arr=("<none>")
        [[ ${#taint_arr[@]} -eq 0 ]] && taint_arr=("<none>")

        local nrows=${#label_arr[@]}
        [[ ${#taint_arr[@]} -gt $nrows ]] && nrows=${#taint_arr[@]}

        local r
        for ((r = 0; r < nrows; r++)); do
            local vals=()
            if [[ $r -eq 0 ]]; then
                vals=("$pool_name" "$node_count" "$(format_cpu ${cpu})" "$(format_memory_for_platform "$platform" "$mem")"
                "$(format_resource ${sys_disk})" "$(format_cpu ${alloc_cpu})"
                "$(format_memory_for_platform "$platform" "$alloc_mem")" "$(format_resource ${alloc_disk})"
                "${label_arr[0]:-}" "${taint_arr[0]:-}")
            else
                vals=("" "" "" "" "" "" "" "" "${label_arr[r]:-}" "${taint_arr[r]:-}")
            fi
            local rowstr=""
            for ((c = 0; c < ncol; c++)); do
                rowstr+="${vals[c]}$SEP"
                local w=$(_disp_width "${vals[c]}")
                ((w > colw[c])) && colw[c]=$w
            done
            table_rows+=("$rowstr")
        done
    done

    # 打印表头 + 整宽分隔线 + 数据行(终端与日志同步)
    local hdr=""
    for ((c = 0; c < ncol; c++)); do
        hdr+="$(_pad_disp "${cols[c]}" "${colw[c]}")"
        ((c < ncol - 1)) && hdr+="$gap"
    done
    local total=0
    for ((c = 0; c < ncol; c++)); do total=$((total + colw[c])); done
    total=$((total + (ncol - 1) * ${#gap}))
    local ruleline=$(printf '%*s' "$total" '' | tr ' ' '-')
    echo "$hdr" | tee -a ${LOG_FILE}
    echo "$ruleline" | tee -a ${LOG_FILE}
    local row
    for row in "${table_rows[@]}"; do
        local cells=()
        IFS="$SEP" read -r -a cells <<<"$row"
        local line=""
        for ((c = 0; c < ncol; c++)); do
            line+="$(_pad_disp "${cells[c]}" "${colw[c]}")"
            ((c < ncol - 1)) && line+="$gap"
        done
        # 去行尾多余空格
        echo "${line%"${line##*[![:space:]]}"}" | tee -a ${LOG_FILE}
    done

    echo "" | tee -a ${LOG_FILE}
    echo "共发现: ${pool_count} 个节点池，${total_nodes} 个节点" | tee -a ${LOG_FILE}

    # -------- 全局节点资源概览 (复用快照，不再次访问API) --------
    echo "" | tee -a ${LOG_FILE}
    echo "节点资源全局概览:" | tee -a ${LOG_FILE}
    printf '%-55s %-8s %-12s %-10s %s\n' "NAME" "READY" "SCHEDULABLE" "ARCH" "NODEPOOL" | tee -a ${LOG_FILE}
    for node in $all_node_names; do
        local schedulable="true"
        [[ "${NODE_SNAPSHOT_UNSCHEDULABLE[$node]:-false}" == "true" ]] && schedulable="false"
        printf '%-55s %-8s %-12s %-10s %s\n' \
            "$node" \
            "${NODE_SNAPSHOT_READY_STATUS[$node]:-Unknown}" \
            "$schedulable" \
            "${NODE_SNAPSHOT_ARCH[$node]:-<unset>}" \
            "${NODE_SNAPSHOT_NODEPOOL[$node]:-<未打nodepool标签>}" | tee -a ${LOG_FILE}
    done

    echo "" >>${LOG_FILE}
    log_info "节点池与节点配置检查性能: 耗时=$(( $(date +%s) - stage_started_at ))s, 节点快照复用=是, 新增Nodes API调用=0"

    if $has_issues; then
        return 1
    fi
    log_success "节点池检测完成，节点池归类与规格标签一致性检查通过"
    return 0
}

# ==================== 节点组契约校验(规格/付费类型/污点 vs 池名声明) ====================
# 与 discover_and_check_nodes(查"池内是否自洽")互补: 本函数查"池实际配置是否符合 nodepool-name 声明"。
# 节点组检测需求核心: 防云管理员错配规格/付费类型/污点导致容器与大数据云主机供需错位或误调度。
# 处置分级(已与需求方确认):
#   - 污点错配(spot池漏污点 / 污点value与池名付费类型不符) -> BLOCK(return 1), 安全关键且语义无歧义
#   - 规格/billing-mode标签错配 -> WARNING 不阻断(风格同 discover_and_check_nodes 的一致性告警)
# 期望规格来源: 解析 node.k8s.te/nodepool-name(必须标签, 形如 ${billing}-${spec}) 中的 -${spec} 段,
#   对比实际 status.capacity; 云厂商预留导致 capacity 略小于标称, 相对差值 <= SPEC_TOLERANCE 视为正常。
#   (instancespec 标签非必须, 不作为权威来源)

# od 与 on-demand 视为等价付费类型
_billing_match() {
    local a="$1" b="$2"
    [[ "$a" == "$b" ]] && return 0
    case "${a}|${b}" in
    "od|on-demand" | "on-demand|od") return 0 ;;
    esac
    return 1
}

check_nodepool_contract() {
    log_step "节点组契约校验(规格/付费类型/污点 vs 池名声明)"

    local platform="$1"
    local stage_started_at=$(date +%s)
    local expected_str=$(get_expected_nodepools "$platform")
    if [[ -z "$expected_str" ]]; then
        log_info "  当前环境(${platform})无节点组规划(物理机/自建)，跳过节点组契约校验"
        record_result "节点组契约校验(规格/付费类型/污点)" "SKIP" "物理机/自建环境无节点组规划"
        return 0
    fi

    if ! ensure_node_snapshot; then
        log_error "节点快照不可用，无法执行节点组契约校验"
        record_result "节点组契约校验(规格/付费类型/污点)" "FAIL" "Nodes API快照读取失败"
        return 1
    fi

    # 按 nodepool-name 标签归类(同 discover_and_check_nodes)
    local all_node_names
    all_node_names=$(get_snapshot_standard_node_names)
    declare -A pool_nodes_map
    local node
    for node in $all_node_names; do
        local np="${NODE_SNAPSHOT_NODEPOOL[$node]:-}"
        [[ -z "$np" ]] && np="<未打nodepool标签>"
        pool_nodes_map["$np"]="${pool_nodes_map[$np]:-} $node"
    done

    # taint_bad: 污点错配(安全关键, 计入FAIL); has_warn: 规格/标签/对账类(计入WARN)
    local taint_bad=false
    local has_warn=false
    local pool_name
    for pool_name in "${!pool_nodes_map[@]}"; do
        [[ "$pool_name" == "<未打nodepool标签>" ]] && continue
        local nodes_in_pool="${pool_nodes_map[$pool_name]}"
        local first_node=$(echo $nodes_in_pool | awk '{print $1}')

        # -- 解析池名: ${billing}-${cpu}c${mem}g --
        local billing="" exp_cpu="" exp_mem=""
        if [[ "$pool_name" =~ ^(reserved|od|on-demand|spot)-([0-9]+)c([0-9]+)g$ ]]; then
            billing="${BASH_REMATCH[1]}"
            exp_cpu="${BASH_REMATCH[2]}"
            exp_mem="${BASH_REMATCH[3]}"
        else
            log_warning "  节点池[${pool_name}]池名不符合规范 \${付费类型}-\${规格}(如 spot-32c128g)，无法据池名做契约校验，请核对 node.k8s.te/nodepool-name 标签拼写"
            has_warn=true
            continue
        fi

        # -- b. 规格契约(WARNING): 期望规格 vs 实际 capacity, 相对差值 <= SPEC_TOLERANCE 视为正常 --
        local cap_cpu="${NODE_SNAPSHOT_CAPACITY_CPU[$first_node]:-}"
        local cap_mem="${NODE_SNAPSHOT_CAPACITY_MEMORY[$first_node]:-}"
        local cap_cpu_cores="${cap_cpu//[A-Za-z]/}"
        [[ "$cap_cpu" == *m ]] && cap_cpu_cores=$(awk "BEGIN{printf \"%.3f\", $cap_cpu_cores/1000}")
        # memory: K8S 通常上报 Ki, 换算为 Gi
        local cap_mem_num="${cap_mem//[A-Za-z]/}"
        local cap_mem_gi=$(awk "BEGIN{printf \"%.2f\", ${cap_mem_num:-0}/1024/1024}")
        if [[ -n "$cap_cpu_cores" ]] && awk "BEGIN{d=($cap_cpu_cores-$exp_cpu)/$exp_cpu; d=(d<0?-d:d); exit !(d>$SPEC_TOLERANCE)}"; then
            log_warning "  节点池[${pool_name}]CPU规格与池名声明不符: 期望 ${exp_cpu}C, 实际 capacity $(format_cpu $cap_cpu)(超出容差${SPEC_TOLERANCE})"
            has_warn=true
        elif [[ -n "$cap_cpu_cores" ]] && awk "BEGIN{exit !($cap_cpu_cores+0 < $exp_cpu+0)}"; then
            log_info "  节点池[${pool_name}]CPU capacity $(format_cpu $cap_cpu) 略低于标称 ${exp_cpu}C, 在容差${SPEC_TOLERANCE}内, 系容器实例预留机制(系统/内核占用)所致, 属正常现象"
        fi
        if [[ -n "$cap_mem_num" ]] && awk "BEGIN{d=($cap_mem_gi-$exp_mem)/$exp_mem; d=(d<0?-d:d); exit !(d>$SPEC_TOLERANCE)}"; then
            log_warning "  节点池[${pool_name}]内存规格与池名声明不符: 期望 ${exp_mem}Gi, 实际 capacity $(format_resource $cap_mem)(超出容差${SPEC_TOLERANCE})"
            has_warn=true
        elif [[ -n "$cap_mem_num" ]] && awk "BEGIN{exit !($cap_mem_gi+0 < $exp_mem+0)}"; then
            log_info "  节点池[${pool_name}]内存 capacity $(format_resource $cap_mem) 略低于标称 ${exp_mem}Gi, 在容差${SPEC_TOLERANCE}内, 系容器实例预留机制(系统/内核/kubelet占用)所致, 属正常现象"
        fi

        # -- c. billing-mode 标签契约(WARNING): 标签值 vs 池名前缀(od/on-demand 互认) --
        for node in $nodes_in_pool; do
            local node_billing="${NODE_SNAPSHOT_BILLING_LABEL[$node]:-}"
            if ! _billing_match "$node_billing" "$billing"; then
                log_warning "  节点池[${pool_name}]节点[${node}]付费类型标签与池名不符: node.k8s.te/billing-mode=${node_billing:-<空>}，池名声明为 ${billing}"
                has_warn=true
            fi
        done

        # -- d. 污点契约(FAIL): 污点错配是安全关键错误, 全程不阻断但在总览中标记为失败 --
        for node in $nodes_in_pool; do
            local taint_val="${NODE_SNAPSHOT_BILLING_TAINT_VALUE[$node]:-}"
            local taint_eff="${NODE_SNAPSHOT_BILLING_TAINT_EFFECT[$node]:-}"
            # d1. spot 池必须有 spot:NoSchedule 污点(不接受中断的服务不应被调度过来)
            if [[ "$billing" == "spot" ]]; then
                if [[ "$taint_val" != "spot" || "$taint_eff" != "NoSchedule" ]]; then
                    log_error "  [污点错配] spot池[${pool_name}]节点[${node}]缺失 node.k8s.te/billing-mode=spot:NoSchedule 污点(当前: ${taint_val:-无}:${taint_eff:-无})，不接受中断的服务可能被误调度到spot节点！"
                    taint_bad=true
                fi
            fi
            # d2. 任一池: 已打 billing-mode 污点但 value 与池名付费类型不符 -> 主动错配
            if [[ -n "$taint_val" ]] && ! _billing_match "$taint_val" "$billing"; then
                log_error "  [污点错配] 节点池[${pool_name}]节点[${node}]污点 node.k8s.te/billing-mode=${taint_val} 与池名付费类型(${billing})不符，存在主动错配风险！"
                taint_bad=true
            fi
        done
    done

    # -- e. 期望/实际对账(WARNING) --
    local p
    for pool_name in "${!pool_nodes_map[@]}"; do
        if [[ "$pool_name" == "<未打nodepool标签>" ]]; then
            log_warning "  存在未打 node.k8s.te/nodepool-name 标签的节点，无法纳入节点组管理，请补打标签"
            has_warn=true
            continue
        fi
        local found=false
        for p in $expected_str; do
            # p 可能是 OR 组 token(如 reserved-4c32g|od-4c32g): 命中任一候选即视为在期望内
            case "|${p}|" in
            *"|${pool_name}|"*)
                found=true
                break
                ;;
            esac
        done
        $found || {
            log_warning "  发现计划外节点池[${pool_name}](不在平台[${platform}]期望节点组[${expected_str}]内)，请确认是否多配或池名拼写错误"
            has_warn=true
        }
    done

    # 全程不阻断: 仅登记结果, 不 exit。污点错配->FAIL, 规格/标签/对账->WARN, 否则 PASS。
    if $taint_bad; then
        log_error "节点组契约校验发现污点错配(详见上述[污点错配]条目)，已记录为失败项，请修复后重跑"
        record_result "节点组契约校验(规格/付费类型/污点)" "FAIL" "存在污点错配(spot池漏污点或污点与池名付费类型不符)，详见日志"
    elif $has_warn; then
        log_warning "节点组契约校验完成: 污点契约通过，但存在规格/付费类型/对账类需关注项"
        record_result "节点组契约校验(规格/付费类型/污点)" "WARN" "污点契约通过；规格/付费类型/对账存在需关注项"
    else
        log_success "节点组契约校验通过(污点/规格/付费类型均符合池名声明)"
        record_result "节点组契约校验(规格/付费类型/污点)" "PASS" "污点/规格/付费类型均符合池名声明"
    fi
    log_info "节点组契约校验性能: 节点快照复用=是, 新增Nodes API调用=0, 耗时=$(( $(date +%s) - stage_started_at ))s"
    return 0
}

# ==================== Pod部署启动检查（并发启动pod,探测所有节点池） ====================
# 解决"on-demand/spot弹性池0节点时kubectl不可见"的检测漏洞:
#   阶段A 按云平台映射(get_expected_nodepools)为每个期望池并发起带nodeSelector的探测Deployment
#         (逼0节点弹性池autoscaler 0->1扩容); 物理机/自建无节点池规划 -> 起单个无nodeSelector Pod
#   阶段B 统一等待全部Pod就绪(总超时180s); 对pending池检测events提前识别"无匹配节点池"
#         结论: 预期X个节点池可调度, 实际Y个可调度; Y<X 阻断交付
# 探测后由 main 调用 discover_and_check_nodes 枚举节点池现状(弹性池节点此时已可见),
# 并对每个就绪池的 Pod 做双向网络连通性测试。

# 从执行机 hosts 生成 Pod hostAliases：只保留有效非回环 IP 与有效主机名；同名冲突保留首次映射。
_valid_probe_host_ip() {
    local ip="$1" octet normalized group groups=() count=0
    if [[ "$ip" == *.* ]]; then
        IFS='.' read -r -a groups <<<"$ip"
        [[ ${#groups[@]} -eq 4 ]] || return 1
        for octet in "${groups[@]}"; do
            [[ "$octet" =~ ^[0-9]{1,3}$ ]] || return 1
            ((10#$octet <= 255)) || return 1
        done
        return 0
    fi
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != *:::* ]] || return 1
    [[ $(grep -o '::' <<<"$ip" | wc -l) -le 1 ]] || return 1
    normalized="${ip//::/:}"
    IFS=':' read -r -a groups <<<"$normalized"
    for group in "${groups[@]:-}"; do
        [[ "$group" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
        ((count++))
    done
    if [[ "$ip" == *'::'* ]]; then
        ((count < 8))
    else
        ((count == 8))
    fi
}

_normalize_probe_hostname() {
    local original="$1" normalized label
    local -a labels=()
    [[ -n "$original" ]] || return 1

    normalized=$(printf '%s' "$original" | tr '[:upper:]' '[:lower:]')
    [[ ${#normalized} -le 253 ]] || return 1
    [[ "$normalized" != .* && "$normalized" != *. && "$normalized" != *..* ]] || return 1

    IFS='.' read -r -a labels <<<"$normalized"
    [[ ${#labels[@]} -gt 0 ]] || return 1
    for label in "${labels[@]}"; do
        [[ ${#label} -ge 1 && ${#label} -le 63 ]] || return 1
        [[ "$label" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || return 1
    done
    printf '%s\n' "$normalized"
}

build_probe_host_aliases() {
    local hosts_file="${HOST_ALIAS_SOURCE_FILE:-/etc/hosts}" line ip rest name original_name normalized_name known mapped
    local -a names=() ips=() aliases=()
    [[ -r "$hosts_file" ]] || {
        log_warning "无法读取执行机 hosts: ${hosts_file}"
        return 0
    }
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        read -r ip rest <<<"$line"
        _valid_probe_host_ip "$ip" || continue
        [[ "$ip" == 127.* || "$ip" == "::1" ]] && continue
        read -r -a aliases <<<"$rest"
        for name in "${aliases[@]:-}"; do
            original_name="$name"
            if ! normalized_name=$(_normalize_probe_hostname "$original_name"); then
                log_warning "执行机hosts主机名不符合Kubernetes RFC1123要求，已丢弃该别名: ${original_name}"
                continue
            fi
            name="$normalized_name"
            if [[ "$name" != "$original_name" ]]; then
                log_warning "执行机hosts主机名含大写字符，已按Kubernetes RFC1123要求转换: ${original_name} -> ${name}"
            fi
            [[ "$name" != localhost* ]] || continue
            known=0
            for mapped in "${names[@]:-}"; do
                [[ "${mapped%%|*}" == "$name" ]] || continue
                known=1
                [[ "${mapped#*|}" == "$ip" ]] || log_warning "执行机 hosts 主机名冲突: ${name} 首次映射=${mapped#*|}，忽略=${ip}"
                break
            done
            [[ $known -eq 1 ]] && continue
            names+=("${name}|${ip}")
            known=0
            for mapped in "${ips[@]:-}"; do [[ "$mapped" == "$ip" ]] && known=1 && break; done
            [[ $known -eq 1 ]] || ips+=("$ip")
        done
    done <"$hosts_file"
    [[ ${#ips[@]} -gt 0 ]] || return 0
    printf '      hostAliases:\n'
    for ip in "${ips[@]:-}"; do
        printf '      - ip: "%s"\n        hostnames:\n' "$ip"
        for mapped in "${names[@]:-}"; do
            [[ "${mapped#*|}" == "$ip" ]] && printf '        - "%s"\n' "${mapped%%|*}"
        done
    done
}

# 生成单个探测Deployment
#  label_pool : probe-pool 标签值(始终非空, 物理机占位用 "default"), 供阶段B按 -l probe-pool=<x> 查询
#  selector_pool : nodeSelector 锁定的真实节点池名; 为空(物理机/自建)则不加 nodeSelector, 任意节点起服
# 解耦二者: 历史bug是标签值与nodeSelector复用同一参数, 物理机传空导致 probe-pool 标签为空串,
#           而查询用 probe-pool=default 永远查不到 -> Pod起来了却被误判超时。
# 三类 billing-mode 污点统一容忍。
_apply_probe_deployment() {
    local dname="$1"
    local label_pool="$2"
    local selector_pool="$3"
    local image="$4"
    local node_selector=""
    [[ -n "$selector_pool" ]] && node_selector="
      nodeSelector:
        node.k8s.te/nodepool-name: \"${selector_pool}\""
    # 物料落盘: 先写 yaml 到测试物料目录, 再 kubectl apply -f 该文件(资源回收后仍可凭此复现)
    local host_aliases
    host_aliases=$(build_probe_host_aliases)
    _ensure_artifact_dir
    local manifest="${ARTIFACT_DIR}/${dname}.yaml"
    cat >"$manifest" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${dname}
  namespace: $NAMESPACE
  labels:
    app: ${PROBE_PREFIX}
    probe-pool: "${label_pool}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${PROBE_PREFIX}
      probe-pool: "${label_pool}"
  template:
    metadata:
      labels:
        app: ${PROBE_PREFIX}
        probe-pool: "${label_pool}"
    spec:${node_selector}
${host_aliases}
      containers:
      - name: nginx-probe
        image: ${image}
        ports:
        - containerPort: 80
        readinessProbe:
          httpGet:
            path: /
            port: 80
          initialDelaySeconds: 5
          periodSeconds: 5
      tolerations:
      - effect: NoSchedule
        key: node.k8s.te/billing-mode
        operator: Equal
        value: reserved
      - effect: NoSchedule
        key: node.k8s.te/billing-mode
        operator: Equal
        value: od
      - effect: NoSchedule
        key: node.k8s.te/billing-mode
        operator: Equal
        value: spot
      - effect: NoSchedule
        key: node.k8s.te/spec-tier
        operator: Equal
        value: large
EOF
    kubectl apply -f "$manifest" >/dev/null 2>&1
}

# 删除所有探测Deployment和临时NodePort Service(弹性池节点随之被autoscaler缩回0)
_clean_probe_deployments() {
    kubectl delete deployment -n "$NAMESPACE" -l app="${PROBE_PREFIX}" --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl delete service -n "$NAMESPACE" -l app="${PROBE_PREFIX}" --ignore-not-found --wait=false >/dev/null 2>&1
}

# 节点池未通过状态的可读解释(供失败行附带说明, 帮助用户定位修复方向)
_classify_probe_failure() {
    # 参数: 容器当前 waiting.reason、kubectl describe pods 输出。
    # 容器等待状态优先于历史 Events：ImagePullBackOff 说明 Pod 已调度到节点，不能误报为调度失败。
    local waiting_reason="$1" pod_desc="$2"
    case "$waiting_reason" in
    ErrImagePull | ImagePullBackOff)
        echo "image-pull-failed"
        return 0
        ;;
    CrashLoopBackOff | CreateContainerConfigError | CreateContainerError | RunContainerError)
        echo "container-start-failed"
        return 0
        ;;
    esac

    if echo "$pod_desc" | grep -qiE "didn't trigger scale-up|did not trigger scale-up|missing matching nodepool|no matching node group|pod didn't trigger scale-up"; then
        echo "no-nodepool"
    elif echo "$pod_desc" | grep -qi "FailedScheduling"; then
        echo "scheduling-failed"
    else
        echo "timeout-unknown"
    fi
}

_pool_fail_reason() {
    case "$1" in
    image-pull-failed)
        echo "Pod已调度到节点，但探测镜像拉取失败；请检查节点到镜像仓库的公网/专线网络、DNS、镜像仓库认证及TKE镜像缓存"
        ;;
    container-start-failed)
        echo "Pod已调度到节点，但容器启动失败；请查看describe中的容器状态、挂载、配置和运行时错误"
        ;;
    scheduling-failed)
        echo "调度失败；请根据describe Events排查资源不足、未容忍污点、nodeSelector/亲和性或节点不可调度"
        ;;
    no-nodepool)
        echo "autoscaler未匹配到该节点池(常见为未采购创建该池/nodepool-name标签拼写错误)"
        ;;
    timeout-unknown)
        echo "探测超时，未能从Pod状态或Events判定根因；请查看describe排查节点、调度器和容器运行时"
        ;;
    *)
        echo "未知状态"
        ;;
    esac
}

# 探测Pod容忍的业务污点(与 _apply_probe_deployment 的 tolerations 保持一致)。
# 形如 node.k8s.te/billing-mode=reserved:NoSchedule
_probe_tolerated_taint() {
    case "$1" in
    node.k8s.te/billing-mode=reserved:NoSchedule | \
        node.k8s.te/billing-mode=od:NoSchedule | \
        node.k8s.te/billing-mode=spot:NoSchedule | \
        node.k8s.te/spec-tier=large:NoSchedule)
        return 0
        ;;
    esac
    return 1
}

# 识别"云平台生命周期机制"自动打的污点(非业务误配), 命中则返回其人类可读释义, 否则返回空。
# 依据上一轮 CCE 实测: route-unreachable / autoscaler 缩容候选 等均由控制面自动管理。
_platform_taint_explain() {
    local key="$1"
    case "$key" in
    node.kubernetes.io/route-unreachable)
        echo "节点路由未就绪或正在缩容(CCE Yangtse 云原生网络在 VPC 路由写好前打此污点, 平台机制)"
        ;;
    node.kubernetes.io/not-ready | node.kubernetes.io/unreachable)
        echo "节点未就绪/失联(kubelet 未上报就绪, 平台内置条件污点)"
        ;;
    node.kubernetes.io/network-unavailable)
        echo "节点网络未就绪(CNI/路由未完成, 平台内置条件污点)"
        ;;
    node.kubernetes.io/unschedulable)
        echo "节点被封锁(cordon, 平台内置条件污点)"
        ;;
    node.kubernetes.io/memory-pressure | node.kubernetes.io/disk-pressure | node.kubernetes.io/pid-pressure)
        echo "节点资源压力(kubelet 内置条件污点)"
        ;;
    node.cloudprovider.kubernetes.io/uninitialized | node.cloudprovider.kubernetes.io/shutdown)
        echo "节点云侧未初始化/关机(cloud-controller 机制)"
        ;;
    DeletionCandidateOfClusterAutoscaler | ToBeDeletedByClusterAutoscaler)
        echo "autoscaler 正在缩容该弹性池(空闲节点被标记为删除候选, 平台机制; 可重试或确认是否需要常驻)"
        ;;
    *)
        echo ""
        ;;
    esac
}

# 诊断 timeout 节点池: 按 nodepool-name 标签过滤节点, 逐节点分析就绪状态与污点,
# 区分"探测已容忍的业务污点 / 已知平台机制污点 / 预期外污点(红色告警)"。
# 解释为何"标签节点存在却调度失败"。结果同时打印并存盘到 desc_file。
_diagnose_timeout_pool() {
    local pname="$1" desc_file="$2"
    local nodes
    nodes=$(kubectl get nodes -l node.k8s.te/nodepool-name="$pname" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
    if [[ -z "$nodes" ]]; then
        log_warning "     诊断: 未发现带标签 node.k8s.te/nodepool-name=${pname} 的节点(可能 autoscaler 已将其缩回, 或标签确实缺失)"
        echo "==== timeout 节点池[${pname}] 诊断: 无匹配标签节点 ====" >>"$desc_file"
        return 0
    fi

    local node
    for node in $nodes; do
        local ready
        ready=$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
        local unsched
        unsched=$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)
        if [[ "$ready" != "True" ]]; then
            log_error "     诊断[${node}]: 节点未就绪(Ready=${ready:-未知})，调度器不会向其派发Pod，请排查节点健康/kubelet"
        else
            log_info "     诊断[${node}]: 节点 Ready=True${unsched:+, unschedulable=$unsched}"
        fi

        # 逐条污点分析: 仅 NoSchedule/NoExecute 会阻断调度; PreferNoSchedule 为软污点(单独不致Pending)
        local taints
        taints=$(kubectl get node "$node" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}' 2>/dev/null)
        if [[ -z "$taints" ]]; then
            log_info "     诊断[${node}]: 无污点。若仍Pending请排查资源不足/nodeSelector/亲和性"
        fi
        local t key effect kv explain blocker_found=false
        while IFS= read -r t; do
            [[ -z "$t" ]] && continue
            key="${t%%=*}"
            effect="${t##*:}"
            kv="${t%:*}" # key=value
            # 探测已容忍的业务污点 -> 不是阻断原因
            if _probe_tolerated_taint "$t"; then
                log_info "     诊断[${node}]: 污点[${t}] 探测Pod已容忍，非阻断原因"
                continue
            fi
            # PreferNoSchedule 软污点单独不致Pending
            if [[ "$effect" == "PreferNoSchedule" ]]; then
                explain=$(_platform_taint_explain "$key")
                log_info "     诊断[${node}]: 软污点[${t}]${explain:+ —— $explain}(PreferNoSchedule不强制阻断)"
                continue
            fi
            # 硬污点(NoSchedule/NoExecute)且探测未容忍 -> 阻断
            blocker_found=true
            explain=$(_platform_taint_explain "$key")
            if [[ -n "$explain" ]]; then
                log_warning "     诊断[${node}]: 阻断污点[${t}] —— ${explain}。探测Pod未容忍故Pending(平台机制, 非业务误配)"
            else
                log_error "     诊断[${node}]: 预期外污点[${t}]!! 该污点非业务/平台已知类型且为${effect}，探测Pod未容忍导致调度失败，请确认是否人为误打或第三方组件注入，按需为业务Pod补容忍或清除该污点"
            fi
        done <<<"$taints"

        if [[ "$ready" == "True" && "$blocker_found" == false && -n "$taints" ]]; then
            log_info "     诊断[${node}]: 未发现阻断性硬污点，超时可能为弹性池扩容竞速/资源不足，可重试确认"
        fi

        # 节点污点快照存盘, 便于事后核对
        {
            echo "==== timeout 节点池[${pname}] 节点[${node}] Ready=${ready} 污点快照 ===="
            echo "${taints:-<无污点>}"
        } >>"$desc_file"
    done
    return 0
}

# 探测结果(供 main 中 item6 枚举之后的网络连通性测试遍历使用):
#   PROBE_READY_POOLS  空格分隔的就绪池名列表(物理机无池时为单个 "default")
#   PROBE_POD_NAME / PROBE_POD_IP  以池名为key的就绪Pod名/IP
declare -gA PROBE_POD_NAME PROBE_POD_IP
PROBE_READY_POOLS=""

# iptables 跨网段持久化提醒(由 ensure_iptables_for_pod_cidr 命中跨/8网段时填充, 供总览登记关注项)
IPTABLES_PERSIST_CIDR=""
IPTABLES_PERSIST_POD_IP=""
IPTABLES_PERSIST_LOCAL_IP=""

# 根据探测启动前的 nodepool-name 快照，找出本轮从“无节点”变为“Pod 可调度”的节点池。
# 这里只证明状态变化；不把节点出现的原因武断归结为 autoscaler。
_probe_newly_available_pools() {
    local existing_snapshot="$1"
    local ready_pools="$2"
    local newly_available=""
    local pool
    for pool in $ready_pools; do
        [[ "$pool" == "default" ]] && continue
        if ! grep -qxF "$pool" <<<"$existing_snapshot"; then
            newly_available="${newly_available} ${pool}"
        fi
    done
    echo "${newly_available# }"
}

_probe_success_detail() {
    local expected="$1"
    local ready_pools="$2"
    local newly_available_pools="$3"
    local detail="全部${expected}档节点池均可调度；就绪节点池:${ready_pools}"
    [[ -n "$newly_available_pools" ]] &&
        detail="${detail}；本次观察到从0节点变为可调度:${newly_available_pools}"
    echo "$detail"
}

pod_deploy_check() {
    log_step "Pod部署启动检查(并发探测所有节点池)"
    ensure_namespace

    local platform="$1"
    local pools_str=$(get_expected_nodepools "$platform")

    # ---- 槽位(slot)模型: 每个 slot 是一档需求, 可能是单池名, 也可能是 "A|B" 二选一 OR 组 ----
    #   slot_order[]      : 各档的原始 token(如 "reserved-4c32g|od-4c32g" 或 "spot-32c128g")
    #   SLOT_MEMBERS[i]   : 该档实际探测的池名(空格分隔), 由 OR 组裁决后确定
    #   POOL_SLOT[name]   : 池名 -> 所属 slot 下标(供就绪后短路同档兄弟)
    #   pool_order[]      : 所有待探测池名的扁平列表(沿用阶段A/B 既有按池名探测的机制)
    local slot_order=()
    declare -A SLOT_MEMBERS
    declare -A POOL_SLOT
    local pool_order=()
    local existing_np=""
    if [[ -n "$pools_str" ]]; then
        existing_np=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.node\.k8s\.te/nodepool-name}{"\n"}{end}' 2>/dev/null)
    fi

    if [[ -z "$pools_str" ]]; then
        # 物理机/自建: 无节点池规划, 用占位池名 default 起一个无 nodeSelector 的 Pod
        # (注意: 占位名须为合法的K8S资源名/标签值, 不能含 <> 等字符)
        slot_order=("default")
        SLOT_MEMBERS[0]="default"
        POOL_SLOT[default]=0
        pool_order=("default")
        log_info "  当前环境无节点池规划(物理机/自建)，起单个无 nodeSelector 探测 Pod"
    else
        read -r -a slot_order <<<"$pools_str"
        # OR 组裁决: 先按现存节点的 nodepool-name 标签选"存在的那个", 都不存在则回退探测全部候选
        local i token
        for i in "${!slot_order[@]}"; do
            token="${slot_order[$i]}"
            if [[ "$token" != *"|"* ]]; then
                # 单池档: 直接探测
                SLOT_MEMBERS[$i]="$token"
            else
                local cands=() existing=() c
                IFS='|' read -r -a cands <<<"$token"
                for c in "${cands[@]}"; do
                    echo "$existing_np" | grep -qx "$c" && existing+=("$c")
                done
                if [[ ${#existing[@]} -gt 0 ]]; then
                    SLOT_MEMBERS[$i]="${existing[*]}"
                    log_info "  二选一档[${token}]按现存节点标签选定: ${BOLD}${existing[*]}${NC}"
                else
                    SLOT_MEMBERS[$i]="${cands[*]}"
                    log_info "  二选一档[${token}]无候选有现存节点，回退并发探测全部候选(任一就绪即过，胜出后即清理其余避免多起弹性节点): ${cands[*]}"
                fi
            fi
            local m
            for m in ${SLOT_MEMBERS[$i]}; do
                POOL_SLOT[$m]=$i
                pool_order+=("$m")
            done
        done
    fi

    declare -A POOL_EXIST
    local current_image="${NGINX_IMAGE}"
    local total_slots=${#slot_order[@]}

    # -------- 阶段A: 按平台映射并发起服探测 --------
    log_section "阶段A: 为${total_slots}档期望节点池(共${#pool_order[@]}个探测目标)并发起服探测"
    local pname
    for pname in "${pool_order[@]}"; do
        POOL_EXIST[$pname]="pending"
        # label_pool 用 pname(始终非空, 供阶段B查询); selector_pool 在物理机占位 default 时传空(不锁节点池)
        local sel_pool="$pname"
        [[ "$pname" == "default" ]] && sel_pool=""
        log_info "  起服探测: ${BOLD}${pname}${NC}"
        _apply_probe_deployment "${PROBE_PREFIX}-${pname}" "$pname" "$sel_pool" "$current_image"
    done

    # -------- 阶段B: 统一等待全部就绪(180s),并对pending池识别"无匹配节点池" --------
    log_section "阶段B: 等待探测Pod就绪(总超时${POD_PROBE_TIMEOUT}s,弹性池冷启动需1~2分钟)"
    local elapsed=0
    local interval=10
    while [[ $elapsed -lt $POD_PROBE_TIMEOUT ]]; do
        local all_done=true

        for pname in "${pool_order[@]}"; do
            # ready / 已归因失败 / sibling-skip 为终态, 不再等待
            case "${POOL_EXIST[$pname]}" in
            ready | image-pull-failed | container-start-failed | no-nodepool | sibling-skip) continue ;;
            esac

            local phase=$(kubectl get pods -n $NAMESPACE -l probe-pool=${pname} -o jsonpath='{.items[0].status.phase}' 2>/dev/null)
            local waiting_reason=$(kubectl get pods -n $NAMESPACE -l probe-pool=${pname} \
                -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)

            if [[ "$phase" == "Running" ]]; then
                POOL_EXIST[$pname]="ready"
                PROBE_POD_NAME[$pname]=$(kubectl get pods -n $NAMESPACE -l probe-pool=${pname} -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
                PROBE_POD_IP[$pname]=$(kubectl get pods -n $NAMESPACE -l probe-pool=${pname} -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)
                # 同档兄弟短路: 该档已有就绪池, 其余仍 pending 的兄弟立即停探并删除其探测Deployment,
                # 避免 OR 组回退场景下同时拉起多个弹性节点(计费)。
                local myslot="${POOL_SLOT[$pname]}"
                local sib
                for sib in ${SLOT_MEMBERS[$myslot]}; do
                    if [[ "$sib" != "$pname" && "${POOL_EXIST[$sib]}" == "pending" ]]; then
                        POOL_EXIST[$sib]="sibling-skip"
                        kubectl delete deployment "${PROBE_PREFIX}-${sib}" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1
                        log_info "  二选一档已由[${pname}]就绪满足，停探并清理同档候选[${sib}](避免多起弹性节点)"
                    fi
                done
                continue
            fi

            local pod_desc=$(kubectl describe pods -n $NAMESPACE -l probe-pool=${pname} 2>/dev/null)
            local failure_state=$(_classify_probe_failure "$waiting_reason" "$pod_desc")
            if [[ "$failure_state" == "image-pull-failed" || "$failure_state" == "container-start-failed" ]]; then
                POOL_EXIST[$pname]="$failure_state"
                log_error "  节点池[${pname}]$(_pool_fail_reason "$failure_state")，停止等待"
                continue
            fi
            # 仅对 autoscaler 明确拒绝的签名提前判负；FailedScheduling 在弹性池0->1时可能是暂态，
            # 留到超时后再按最终 Events 分类，避免健康弹性池被过早判失败。
            if [[ "$failure_state" == "no-nodepool" ]]; then
                POOL_EXIST[$pname]="no-nodepool"
                log_warning "  节点池[${pname}]无匹配节点池/autoscaler拒绝扩容(疑似未打标签或未采购该池)，停止等待"
                continue
            fi

            all_done=false
        done

        $all_done && break

        # 进度按"档"统计就绪(OR 组任一就绪即算该档就绪)
        local ready_slots_now=0 si
        for si in "${!slot_order[@]}"; do
            local mm
            for mm in ${SLOT_MEMBERS[$si]}; do
                [[ "${POOL_EXIST[$mm]}" == "ready" ]] && {
                    ((ready_slots_now++))
                    break
                }
            done
        done

        sleep $interval
        ((elapsed += interval))
        log_info "  探测中... 已等待${elapsed}s/${POD_PROBE_TIMEOUT}s (就绪 ${ready_slots_now}/${total_slots} 档)"
    done

    # 未达终态的池在超时后按最终状态/Events精确分类(sibling-skip不算失败),并落盘describe。
    for pname in "${pool_order[@]}"; do
        case "${POOL_EXIST[$pname]}" in
        ready | image-pull-failed | container-start-failed | no-nodepool | sibling-skip) ;;
        *)
            local final_waiting_reason=$(kubectl get pods -n $NAMESPACE -l probe-pool=${pname} \
                -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)
            local final_desc=$(kubectl describe pods -n $NAMESPACE -l probe-pool=${pname} 2>/dev/null)
            POOL_EXIST[$pname]=$(_classify_probe_failure "$final_waiting_reason" "$final_desc")
            log_warning "  节点池[${pname}]探测未就绪: $(_pool_fail_reason "${POOL_EXIST[$pname]}")"
            ;;
        esac
    done

    # 为所有未通过节点池(timeout/no-nodepool)统一保存 Pod describe 到测试物料目录
    _ensure_artifact_dir
    for pname in "${pool_order[@]}"; do
        case "${POOL_EXIST[$pname]}" in
        ready | sibling-skip) ;;
        *)
            local desc_file="${ARTIFACT_DIR}/describe_pod_${PROBE_PREFIX}-${pname}.txt"
            {
                echo "==== 未通过节点池[${pname}] 状态=${POOL_EXIST[$pname]} Pod describe ===="
                kubectl describe pods -n "$NAMESPACE" -l probe-pool=${pname} 2>&1
            } >"$desc_file"
            ;;
        esac
    done

    # -------- 阶段性结论: 按"档"统计 预期X档可调度 / 实际Y档可调度(OR 组任一就绪即该档通过) --------
    # 不阻断策略: 未通过的档红色标注原因, 就绪档继续后续检查(网络连通性等)。
    local expected=$total_slots
    local ready=0
    local failed_slots=""
    PROBE_READY_POOLS=""
    local si
    for si in "${!slot_order[@]}"; do
        local token="${slot_order[$si]}"
        local slot_ready=false
        local m
        for m in ${SLOT_MEMBERS[$si]}; do
            if [[ "${POOL_EXIST[$m]}" == "ready" ]]; then
                slot_ready=true
                PROBE_READY_POOLS="${PROBE_READY_POOLS} ${m}"
            fi
        done
        if $slot_ready; then
            ((ready++))
        else
            # 该档所有候选均未就绪: 逐候选红色标注原因 + 落盘/诊断
            failed_slots="${failed_slots} [${token}]"
            for m in ${SLOT_MEMBERS[$si]}; do
                local st="${POOL_EXIST[$m]}"
                local desc_file="${ARTIFACT_DIR}/describe_pod_${PROBE_PREFIX}-${m}.txt"
                log_error "  ✗ 节点池[${m}]未通过: 状态=${st} —— $(_pool_fail_reason "$st")"
                log_error "     排查详情(describe)已存盘: ${desc_file}"
                [[ "$st" == "scheduling-failed" || "$st" == "timeout-unknown" ]] && _diagnose_timeout_pool "$m" "$desc_file"
            done
            [[ "$token" == *"|"* ]] && log_error "  (二选一档[${token}]的候选均未就绪，该档判未通过)"
        fi
    done
    local ready_pools_display="${PROBE_READY_POOLS# }"
    local newly_available_pools
    newly_available_pools=$(_probe_newly_available_pools "$existing_np" "$ready_pools_display")
    log_info "阶段性结论: 预期 ${expected} 档节点池可调度，实际 ${ready} 档可调度；就绪节点池: ${ready_pools_display:-无}"

    if [[ $ready -lt $expected ]]; then
        log_error "Pod部署启动检查: 存在未通过节点池档[${failed_slots# }]，原因已红色标注于上。按非阻断策略不中断流程，继续对 ${ready} 档就绪节点池执行后续检查"
        log_error "请到控制台检查修复节点池配置(污点/标签/采购)，并重试确认所有节点池就绪后再进行业务服部署！如客户需求仅需部分节点池就绪可忽略本提示。"
        if [[ $ready -eq 0 ]]; then
            record_result "Pod部署启动检查(节点池可调度性)" "FAIL" "预期${expected}档节点池，0档可调度；就绪节点池:无；全部未通过:${failed_slots# }"
        else
            record_result "Pod部署启动检查(节点池可调度性)" "FAIL" "预期${expected}档，仅${ready}档可调度；就绪节点池:${ready_pools_display}；未通过:${failed_slots# }"
        fi
    else
        log_success "Pod部署启动检查通过：全部${expected}档节点池均可调度起Pod(就绪节点池: ${ready_pools_display})"
        local success_detail
        success_detail=$(_probe_success_detail "$expected" "$ready_pools_display" "$newly_available_pools")
        if [[ -n "$newly_available_pools" ]]; then
            log_success "本次观察到节点池从0节点变为可调度: ${newly_available_pools}（符合autoscaler 0->1扩容结果）"
        fi
        record_result "Pod部署启动检查(节点池可调度性)" "PASS" "$success_detail"
    fi
    # 注意: 不在此清理探测资源——就绪池的探测Deployment需存活到 run_network_checks_per_pool 做完网络测试后统一清理
    return 0
}

# ==================== Pod部署与镜像拉取函数 ====================
# 逻辑：创建deployment -> 检测镜像拉取失败 -> patch新镜像并等待RS重建 -> 避免多RS残留
deploy_test_nginx() {
    log_step "测试K8S环境部署Pod"

    local current_image="${NGINX_IMAGE}"
    local deployment_name="nginx-test"

    log_info "使用镜像: ${current_image}"

    # 使用声明式Deployment模版，支持spot和reserved两种billing-mode污点容忍
    cat <<EOF | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-test
  namespace: $NAMESPACE
  labels:
    app: nginx-test
spec:
  replicas: 1
  selector:
    matchLabels:
      app: nginx-test
  template:
    metadata:
      labels:
        app: nginx-test
    spec:
      containers:
      - name: nginx-test
        image: ${current_image}
        imagePullPolicy: Always
        ports:
        - containerPort: 80
        readinessProbe:
          httpGet:
            path: /
            port: 80
          initialDelaySeconds: 5
          periodSeconds: 5
      tolerations:
      - effect: NoSchedule
        key: node.k8s.te/billing-mode
        operator: Equal
        value: spot
      - effect: NoSchedule
        key: node.k8s.te/billing-mode
        operator: Equal
        value: reserved
      - effect: NoSchedule
        key: node.k8s.te/spec-tier
        operator: Equal
        value: large
EOF

    # 等待Pod启动
    echo "等待Pod启动, 预期2分钟内启动..."
    sleep 5
    local TIMEOUT=120
    local elapsed=0
    local POD_READY=false
    POD_NAME=""
    POD_IP=""

    while [ $elapsed -lt $TIMEOUT ]; do
        local pod_phase=$(kubectl get pods -n $NAMESPACE -l app=${deployment_name} -o jsonpath='{.items[0].status.phase}' 2>/dev/null)

        # 检测镜像拉取失败（通过 containerStatus 判断）
        local container_state=$(kubectl get pods -n $NAMESPACE -l app=${deployment_name} \
            -o jsonpath='{.items[0].status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)

        if [[ "$container_state" == "ErrImagePull" || "$container_state" == "ImagePullBackOff" ]]; then
            # 镜像统一来自 docker-ta.thinkingdata.cn(与实际部署一致), 无备用仓库可回退。
            # 拉取失败大概率是容器集群网络策略未放行该仓库 —— 强提示并判负。
            log_error "${IMAGE_PULL_FAIL_HINT}"
            kubectl describe pods -n $NAMESPACE -l app=${deployment_name} >>${LOG_FILE} 2>&1
            return 1
        fi

        if [[ "$pod_phase" == "Running" ]]; then
            POD_READY=true
            POD_NAME=$(kubectl get pods -n $NAMESPACE -l app=${deployment_name} -o jsonpath='{.items[0].metadata.name}')
            POD_IP=$(kubectl get pods -n $NAMESPACE -l app=${deployment_name} -o jsonpath='{.items[0].status.podIP}')
            break
        fi

        echo "等待Pod启动... (状态: ${pod_phase:-未知})"
        sleep 5
        ((elapsed += 5))
    done

    if ! $POD_READY; then
        log_error "Pod未在${TIMEOUT}秒内启动，请执行以下命令人工排查:"
        log_error "常见原因："
        log_error "  1. 镜像仓库 docker-ta.thinkingdata.cn 无法访问(大概率容器集群网络策略未放行): ${IMAGE_PULL_FAIL_HINT}"
        log_error "  2. K8S无可用实例资源供调度"
        log_error "  3. 节点存在spot和reserved两种billing-mode污点之外其他意外污点"
        log_error "kubectl describe pods -n $NAMESPACE -l app=${deployment_name}"
        kubectl describe pods -n $NAMESPACE -l app=${deployment_name} >>${LOG_FILE} 2>&1
        return 1
    fi

    log_info "Pod Name: $POD_NAME"
    log_info "Pod IP: $POD_IP"
    log_info "使用镜像: $current_image"
    log_success "K8S环境部署Pod正常"
    kubectl get pods -n $NAMESPACE -l app=${deployment_name} -o wide >>${LOG_FILE}
    return 0
}

# ==================== Pod访问数数公网仓库连通性检查 ====================
# 判定边界：
#   - 只允许 https:// 初始URL；curl重定向也只能继续使用HTTPS。
#   - 2xx/3xx、401/403/404说明仓库端已通过TLS返回HTTP响应，视为网络连通。
#   - DNS/TCP/TLS/超时、HTTP降级、5xx或无合格客户端均失败。
#   - wget兜底使用 --max-redirect=0，不跟随任何重定向，从机制上保证不会降级访问HTTP。
PUBLIC_REPOSITORY_LAST_DETAIL=""
PUBLIC_REPOSITORY_LAST_ARTIFACT=""

_repository_probe_name() {
    case "$1" in
    *ta-repository.oss-accelerate.aliyuncs.com*) printf 'ta-repository' ;;
    *docker-ta.thinkingdata.cn*) printf 'docker-ta' ;;
    *) printf 'unknown-repository' ;;
    esac
}

_run_pod_https_repository_probe() {
    local pod="$1" url="$2"
    kubectl exec "$pod" -n "$NAMESPACE" -- sh -c '
url="$1"
connect_timeout="$2"
max_time="$3"
case "$url" in
    https://*) ;;
    *)
        printf "probe_client=invalid;exit_code=2;http_code=000;url_effective=%s\n" "$url"
        printf "HTTPS_REQUIRED: only https:// repository URLs are allowed\n" >&2
        exit 2
        ;;
esac

if command -v curl >/dev/null 2>&1; then
    output=$(curl --proto "=https" --proto-redir "=https" --location \
        --silent --show-error --output /dev/null \
        --connect-timeout "$connect_timeout" --max-time "$max_time" \
        --write-out "http_code=%{http_code};remote_ip=%{remote_ip};remote_port=%{remote_port};time_connect=%{time_connect};time_appconnect=%{time_appconnect};url_effective=%{url_effective}" \
        "$url" 2>&1)
    probe_rc=$?
    http_code=$(printf "%s\n" "$output" | sed -n "s/.*http_code=\([0-9][0-9][0-9]\).*/\1/p" | tail -1)
    effective=$(printf "%s\n" "$output" | sed -n "s/.*url_effective=\([^;]*\).*/\1/p" | tail -1)
    printf "probe_client=curl;exit_code=%s;http_code=%s;url_effective=%s\n" \
        "$probe_rc" "${http_code:-000}" "${effective:-$url}"
    printf "%s\n" "$output"
    exit "$probe_rc"
fi

if command -v wget >/dev/null 2>&1; then
    output=$(wget --server-response --spider --timeout="$max_time" --tries=1 --max-redirect=0 "$url" 2>&1)
    probe_rc=$?
    http_code=$(printf "%s\n" "$output" | awk "/^  HTTP\// { code=\$2 } END { print code }")
    redirect_location=$(printf "%s\n" "$output" | awk "tolower(\$1) == \"location:\" { location=\$2 } END { gsub(/\\r/, \"\", location); print location }")
    printf "probe_client=wget;exit_code=%s;http_code=%s;url_effective=%s;redirect_location=%s\n" \
        "$probe_rc" "${http_code:-000}" "$url" "$redirect_location"
    printf "%s\n" "$output"
    exit "$probe_rc"
fi

printf "probe_client=missing;exit_code=127;http_code=000;url_effective=%s\n" "$url"
printf "PROBE_CLIENT_MISSING: neither strict-HTTPS curl nor wget exists in probe image\n" >&2
exit 127
' sh "$url" "$PUBLIC_REPOSITORY_CONNECT_TIMEOUT" "$PUBLIC_REPOSITORY_MAX_TIME"
}

_classify_https_repository_probe() {
    local output="$1" command_rc="$2" header client probe_rc http_code effective redirect_location
    header="$(printf '%s\n' "$output" | head -1)"
    client="$(printf '%s' "$header" | sed -n 's/.*probe_client=\([^;]*\).*/\1/p')"
    probe_rc="$(printf '%s' "$header" | sed -n 's/.*exit_code=\([0-9][0-9]*\).*/\1/p')"
    http_code="$(printf '%s' "$header" | sed -n 's/.*http_code=\([0-9][0-9][0-9]\).*/\1/p')"
    effective="$(printf '%s' "$header" | sed -n 's/.*url_effective=\([^;]*\).*/\1/p')"
    redirect_location="$(printf '%s' "$header" | sed -n 's/.*redirect_location=\([^;]*\).*/\1/p')"
    [[ -n "$client" && -n "$probe_rc" && -n "$http_code" && "$effective" == https://* ]] || return 1

    case "$client" in
    curl)
        [[ "$probe_rc" -eq 0 ]] || return 1
        case "$http_code" in
        2?? | 3?? | 401 | 403 | 404) return 0 ;;
        esac
        ;;
    wget)
        # wget不跟随重定向；3xx仅在Location保持HTTPS或使用相对URL时通过。
        case "$http_code" in
        2?? | 401 | 403 | 404) return 0 ;;
        3??)
            case "$redirect_location" in
            https://* | /* | ./* | ../* | \?*) return 0 ;;
            *) return 1 ;;
            esac
            ;;
        esac
        ;;
    esac
    [[ "$command_rc" -eq 0 ]] || return 1
    return 1
}

probe_pod_https_repository() {
    local pod="$1" scope="$2" url="$3" repo_name safe_scope output rc=0 artifact
    repo_name="$(_repository_probe_name "$url")"
    safe_scope="$(printf '%s' "$scope" | tr -c 'A-Za-z0-9._-' '_')"
    _ensure_artifact_dir
    artifact="$ARTIFACT_DIR/https-repository-${safe_scope}-${repo_name}.txt"
    if output="$(_run_pod_https_repository_probe "$pod" "$url" 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    {
        printf 'scope=%s\npod=%s\nurl=%s\ncommand_exit_code=%s\n' "$scope" "$pod" "$url" "$rc"
        printf '%s\n' "$output"
    } >"$artifact"
    PUBLIC_REPOSITORY_LAST_ARTIFACT="$artifact"
    if _classify_https_repository_probe "$output" "$rc"; then
        PUBLIC_REPOSITORY_LAST_DETAIL="${scope}->${url} HTTPS/DNS/TCP/TLS/HTTP响应正常"
        log_success "${scope} Pod可通过HTTPS访问${url}"
        return 0
    fi
    PUBLIC_REPOSITORY_LAST_DETAIL="${scope}->${url}失败(诊断:${artifact})"
    log_error "${scope} Pod无法通过严格HTTPS访问${url}；不会回退HTTP。诊断: ${artifact}"
    return 1
}

run_standard_public_repository_checks() {
    local pname pod url total=0 failed=0 failures=""
    if [[ -z "${PROBE_READY_POOLS// /}" ]]; then
        record_result "Pod访问数数公网仓库连通性" "SKIP" "无就绪节点池可供测试"
        return 0
    fi
    log_step "Pod访问数数公网仓库连通性检查(严格HTTPS)"
    for pname in $PROBE_READY_POOLS; do
        pod="${PROBE_POD_NAME[$pname]:-}"
        if [[ -z "$pod" ]]; then
            ((failed++))
            failures="${failures} ${pname}->缺少就绪Pod"
            continue
        fi
        for url in "${PUBLIC_REPOSITORY_URLS[@]}"; do
            ((total++))
            probe_pod_https_repository "$pod" "$pname" "$url" || {
                ((failed++))
                failures="${failures} ${PUBLIC_REPOSITORY_LAST_DETAIL}"
            }
        done
    done
    if [[ $failed -eq 0 ]]; then
        record_result "Pod访问数数公网仓库连通性" "PASS" \
            "$(wc -w <<<"$PROBE_READY_POOLS")个就绪节点池均可访问${#PUBLIC_REPOSITORY_URLS[@]}个HTTPS仓库"
        return 0
    fi
    record_result "Pod访问数数公网仓库连通性" "FAIL" \
        "${failed}/${total}个节点池×仓库组合失败:${failures# }"
    return 1
}

run_serverless_public_repository_checks() {
    local pod="$1" node="$2" url total=0 failed=0 failures=""
    log_step "Serverless Pod访问数数公网仓库连通性检查(${node}, 严格HTTPS)"
    for url in "${PUBLIC_REPOSITORY_URLS[@]}"; do
        ((total++))
        probe_pod_https_repository "$pod" "serverless-${node}" "$url" || {
            ((failed++))
            failures="${failures} ${PUBLIC_REPOSITORY_LAST_DETAIL}"
        }
    done
    if [[ $failed -eq 0 ]]; then
        serverless_record_result "Serverless/Pod访问数数公网仓库连通性(${node})" "PASS" \
            "${#PUBLIC_REPOSITORY_URLS[@]}个HTTPS仓库均连通"
        return 0
    fi
    serverless_record_result "Serverless/Pod访问数数公网仓库连通性(${node})" "FAIL" \
        "${failed}/${total}个HTTPS仓库失败:${failures# }"
    return 1
}

# ==================== iptables放行Pod网段 ====================
# 当Pod IP与本机IP不在同一/8网段时，在本机iptables放行Pod所在/8网段，
# 确保后续本地服务器<->Pod双向网络连通性检查不会因iptables拦截而失败。
# 注意：仅在脚本执行所在机(ta1)本地放行；分布式集群其余节点需用户手动配置。
ensure_iptables_for_pod_cidr() {
    log_section "确保iptables放行Pod网段"

    if [[ -z "$POD_IP" ]]; then
        log_warning "未获取到Pod IP，跳过iptables放行"
        return 0
    fi

    # 本机IP：复用脚本约定，从 /etc/hosts 取 ta1 对应IP
    local local_ip=$(grep -w ta1 /etc/hosts | head -1 | awk '{print $1}')
    if [[ -z "$local_ip" ]]; then
        log_warning "未在 /etc/hosts 找到 ta1 条目，无法确定本机IP，跳过同网段判断"
        return 0
    fi

    # 取首段做/8网段比较
    local pod_octet1="${POD_IP%%.*}"
    local local_octet1="${local_ip%%.*}"

    if [[ "$pod_octet1" == "$local_octet1" ]]; then
        log_success "Pod IP(${POD_IP})与本机IP(${local_ip})处于同一/8网段(${local_octet1}.0.0.0/8)，无需额外放行"
        return 0
    fi

    local pod_cidr="${pod_octet1}.0.0.0/8"
    log_info "Pod IP(${POD_IP})与本机IP(${local_ip})不在同一/8网段，本机iptables放行Pod网段: ${pod_cidr}"
    # 记录跨网段事实, 供总览登记"需在 install.properties 持久化放行"的关注项(取首次命中的Pod IP)
    IPTABLES_PERSIST_CIDR="$pod_cidr"
    IPTABLES_PERSIST_POD_IP="$POD_IP"
    IPTABLES_PERSIST_LOCAL_IP="$local_ip"

    if ! command -v iptables &>/dev/null; then
        log_warning "未检测到iptables命令，跳过自动放行，请手动放行Pod网段: ${pod_cidr}"
        return 0
    fi

    # 幂等放行：规则已存在(-C成功)则跳过，否则追加(-A)
    local proto
    for proto in udp tcp; do
        if iptables -C INPUT -s "${pod_cidr}" -p "${proto}" -j ACCEPT &>/dev/null; then
            log_info "iptables已存在放行规则(${proto} ${pod_cidr})，跳过"
        else
            iptables -A INPUT -s "${pod_cidr}" -p "${proto}" -j ACCEPT
            log_info "已添加iptables放行规则: -A INPUT -s ${pod_cidr} -p ${proto} -j ACCEPT"
        fi
    done

    # 持久化iptables规则
    service iptables save &>/dev/null && log_info "iptables规则已持久化(service iptables save)" ||
        log_warning "iptables规则持久化失败(service iptables save)，重启后可能失效，请手动确认"

    log_success "本机iptables已放行Pod网段: ${pod_cidr}"
    log_warning "建议将cloud.intranet.segment=${pod_cidr}策略持久化到install.properties中确保全集群内网放行！"

    # 分布式集群提示：除ta1外若存在其他ta节点，本脚本不自动处理，提醒用户在install.properties配置Pod网段
    local ta_hosts_count=$(grep -E -c '[[:space:]]ta[0-9]+([[:space:]]|$)' /etc/hosts 2>/dev/null)
    if [[ "${ta_hosts_count:-0}" -gt 1 ]]; then
        log_warning "检测到分布式集群环境(本脚本仅放行了本机ta1的iptables)，建议在install.properties中配置 cloud.intranet.segment=${pod_cidr} 持久化放行全集群内网！"
    fi

    return 0
}

test_localhost_to_pod_connectivity() {
    log_step "本地服务器访问Pod网络连通性检查(兼容性验证)"
    if curl --fail --silent --show-error --connect-timeout 5 --max-time 10 "http://${POD_IP}/" >/dev/null 2>&1; then
        log_success "测试本地服务器访问POD网络正常"
        return 0
    fi
    log_warning "本地服务器无法直连Pod IP(${POD_IP})，这属于兼容性关注项，可能原因："
    log_warning "  1. 本地服务器和K8S绑定的安全组未相互放行所有流量"
    log_warning "  2. K8S CNI未允许直连Pod ip，常见于内置/自建K8S"
    log_warning "可能影响：这并不意味着无法部署服务，请以下方探测K8S service结果为准；如service探测通过则认为网络通畅，反之则一定不通畅需要检查放行网络安全策略！"
    return 1
}

_capture_service_diagnostics() {
    local service_name="$1" detail="${ARTIFACT_DIR}/describe_service_${1}.txt"
    {
        echo "==== Service ${service_name} ===="
        kubectl describe service "$service_name" -n "$NAMESPACE" 2>&1
        echo "==== Endpoints ${service_name} ===="
        kubectl get endpoints "$service_name" -n "$NAMESPACE" -o yaml 2>&1
        echo "==== EndpointSlices selector service-name=${service_name} ===="
        kubectl get endpointslice -n "$NAMESPACE" -l "kubernetes.io/service-name=${service_name}" -o yaml 2>&1
    } >"$detail"
    log_error "Service诊断已存盘: ${detail}"
}

# 等待 Endpoint 控制器之后的 kube-proxy/CNI 数据面同步。成功条件与原探测一致：HTTP 200
# 且 nginx 首页特征存在；每次失败均保留最后一次输出供诊断文件引用。
curl_service_with_retry() {
    local stage="$1" start="$SECONDS" interval=2
    local deadline=$((SECONDS + SERVICE_DATA_PLANE_RETRY_TIMEOUT))
    local elapsed remaining sleep_seconds
    shift
    SERVICE_CURL_BODY=""
    SERVICE_CURL_RC=1
    SERVICE_CURL_ATTEMPTS=0
    while :; do
        SERVICE_CURL_BODY=$("$@" 2>&1)
        SERVICE_CURL_RC=$?
        ((SERVICE_CURL_ATTEMPTS++))
        if [[ $SERVICE_CURL_RC -eq 0 && "$SERVICE_CURL_BODY" == *"Welcome to nginx!"* ]]; then
            return 0
        fi
        elapsed=$((SECONDS - start))
        remaining=$((deadline - SECONDS))
        if [[ $remaining -le 0 ]]; then
            return 1
        fi
        log_info "等待Service数据面同步(${stage}): 已等待${elapsed}s/${SERVICE_DATA_PLANE_RETRY_TIMEOUT}s，exit_code=${SERVICE_CURL_RC}"
        sleep_seconds=$interval
        ((sleep_seconds > remaining)) && sleep_seconds=$remaining
        sleep "$sleep_seconds"
    done
}

# 为指定节点池创建临时 NodePort Service，先验证集群内 Service，再验证 NodePort 和 ta1 入口。
test_localhost_to_service_connectivity() {
    local pname="$1" service_name="${PROBE_PREFIX}-${pname}-svc"
    local manifest="${ARTIFACT_DIR}/${service_name}.yaml"
    local pod_node node_ip node_port cluster_ip endpoint_ips elapsed=0
    local body rc stage_file

    log_step "本地服务器访问Kubernetes Service连通性检查(NodePort)"
    _ensure_artifact_dir
    cat >"$manifest" <<EOF_SERVICE
apiVersion: v1
kind: Service
metadata:
  name: ${service_name}
  namespace: ${NAMESPACE}
  labels:
    app: ${PROBE_PREFIX}
    probe-pool: "${pname}"
spec:
  type: NodePort
  externalTrafficPolicy: Cluster
  selector:
    app: ${PROBE_PREFIX}
    probe-pool: "${pname}"
  ports:
    - name: http
      protocol: TCP
      port: 80
      targetPort: 80
EOF_SERVICE
    if ! kubectl apply -f "$manifest" >/dev/null 2>&1; then
        log_error "节点池[${pname}]创建NodePort Service失败: ${service_name}，请检查Service创建RBAC权限"
        return 1
    fi

    node_port=$(kubectl get service "$service_name" -n "$NAMESPACE" -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null)
    cluster_ip=$(kubectl get service "$service_name" -n "$NAMESPACE" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
    pod_node=$(kubectl get pod "$POD_NAME" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
    node_ip=$(kubectl get node "$pod_node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)
    if [[ -z "$node_port" || -z "$cluster_ip" || -z "$pod_node" || -z "$node_ip" ]]; then
        log_error "节点池[${pname}]无法获取Service ClusterIP/NodePort或探测Pod所在节点InternalIP(service=${service_name}, clusterIP=${cluster_ip:-未知}, node=${pod_node:-未知}, port=${node_port:-未知})"
        _capture_service_diagnostics "$service_name"
        return 1
    fi

    while [[ $elapsed -lt 30 ]]; do
        endpoint_ips=$(kubectl get endpoints "$service_name" -n "$NAMESPACE" -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)
        if printf '%s\n' "$endpoint_ips" | tr ' ' '\n' | grep -qx "$POD_IP"; then break; fi
        sleep 2
        ((elapsed += 2))
    done
    if ! printf '%s\n' "$endpoint_ips" | tr ' ' '\n' | grep -qx "$POD_IP"; then
        log_error "节点池[${pname}]的Service ${service_name} 在30秒内未发现就绪Endpoint(PodIP=${POD_IP})，无法确认集群内Service正常"
        _capture_service_diagnostics "$service_name"
        return 1
    fi

    stage_file="${ARTIFACT_DIR}/curl_service_${service_name}_clusterip.txt"
    curl_service_with_retry "集群内Service(ClusterIP)" kubectl exec "$POD_NAME" -n "$NAMESPACE" -- curl --fail --silent --show-error --connect-timeout 5 --max-time 10 "http://${cluster_ip}:80/"
    rc=$SERVICE_CURL_RC
    body=$SERVICE_CURL_BODY
    printf 'stage=集群内Service(ClusterIP)\nattempts=%s\nexit_code=%s\n%s\n' "$SERVICE_CURL_ATTEMPTS" "$rc" "$body" >"$stage_file"
    if [[ $rc -ne 0 || "$body" != *"Welcome to nginx!"* ]]; then
        log_error "节点池[${pname}]集群内Service(ClusterIP)异常: ${cluster_ip}:80，NodePort入口测试无意义"
        _capture_service_diagnostics "$service_name"
        return 1
    fi
    log_success "节点池[${pname}]集群内Service(ClusterIP)正常: ${cluster_ip}:80"

    stage_file="${ARTIFACT_DIR}/curl_service_${service_name}_pod_nodeport.txt"
    curl_service_with_retry "Pod内访问NodePort" kubectl exec "$POD_NAME" -n "$NAMESPACE" -- curl --fail --silent --show-error --connect-timeout 5 --max-time 10 "http://${node_ip}:${node_port}/"
    rc=$SERVICE_CURL_RC
    body=$SERVICE_CURL_BODY
    printf 'stage=Pod内访问NodePort\nattempts=%s\nexit_code=%s\n%s\n' "$SERVICE_CURL_ATTEMPTS" "$rc" "$body" >"$stage_file"
    if [[ $rc -ne 0 || "$body" != *"Welcome to nginx!"* ]]; then
        log_error "节点池[${pname}]Pod内访问NodePort失败: ${node_ip}:${node_port}，请排查NodePort数据面、kube-proxy或CNI"
        _capture_service_diagnostics "$service_name"
        return 1
    fi
    log_success "节点池[${pname}]Pod内访问NodePort正常: ${node_ip}:${node_port}"

    log_info "测试本地服务器 -> NodePort Service: ${node_ip}:${node_port} -> ${service_name} -> 节点池[${pname}]探测Pod"
    stage_file="${ARTIFACT_DIR}/curl_service_${service_name}_ta1_nodeport.txt"
    curl_service_with_retry "ta1访问NodePort" curl --fail --silent --show-error --connect-timeout 5 --max-time 10 "http://${node_ip}:${node_port}/"
    rc=$SERVICE_CURL_RC
    body=$SERVICE_CURL_BODY
    printf 'stage=ta1访问NodePort\nattempts=%s\nexit_code=%s\n%s\n' "$SERVICE_CURL_ATTEMPTS" "$rc" "$body" >"$stage_file"
    if [[ $rc -eq 0 && "$body" == *"Welcome to nginx!"* ]]; then
        log_success "节点池[${pname}]本地服务器访问Kubernetes Service正常(Node=${node_ip}, NodePort=${node_port})"
        return 0
    fi
    log_error "节点池[${pname}]本地服务器无法访问Kubernetes Service(${node_ip}:${node_port}, service=${service_name})"
    log_error "可能原因：1. 本地服务器和K8S绑定的安全组未相互放行所有流量；2. 本地服务器、K8S Node路由异常，特殊Case可团队内沟通反馈"
    _capture_service_diagnostics "$service_name"
    return 1
}

test_pod_to_localhost_connectivity() {
    log_step "Pod访问本地服务器网络连通性检查"
    LOCAL_SERVER_IP=$(grep -w ta1 /etc/hosts | head -1 | awk '{print $1}')
    LOCAL_SERVER_PORT=19039

    if [[ -z "$LOCAL_SERVER_IP" ]]; then
        log_error "未在 /etc/hosts 中找到 ta1 主机条目，无法确定本地服务器IP，跳过Pod访问本地服务器检测"
        log_error "  请确认 /etc/hosts 中已配置 ta1 -> 本地服务器IP 映射"
        return 1
    fi

    if nc -z -w 2 $LOCAL_SERVER_IP $LOCAL_SERVER_PORT 2>/dev/null; then
        log_info "确认本地ta1监听的监控端口: $LOCAL_SERVER_IP:$LOCAL_SERVER_PORT [OK]"
    else
        LOCAL_SERVER_PORT=9100
        log_info "切换为exporter端口: $LOCAL_SERVER_IP:$LOCAL_SERVER_PORT"
    fi

    log_info "测试从Pod访问本地服务器: $LOCAL_SERVER_IP:$LOCAL_SERVER_PORT"

    if kubectl exec "$POD_NAME" -n "$NAMESPACE" -- curl -LsS -m 10 "http://$LOCAL_SERVER_IP:$LOCAL_SERVER_PORT/metrics" &>/dev/null; then
        log_success "测试Pod访问本地服务器正常"
        return 0
    else
        log_error "错误：Pod无法访问本地服务器，可能原因："
        log_error "1. 本地服务器iptables阻止了与K8S之间的通信"
        return 1
    fi
}

# ==================== 混合部署: 解析集群外置 MySQL 探测目标 ====================
# 逐行扫描 application.yml 中所有非注释 jdbc:mysql:// URL，提取主机:端口并去重。
# 不读取 /etc/hosts、不预解析 DNS；让每个探测 Pod 直接连接配置原值，以验证其自身
# 的 DNS、路由和安全组。仅做 TCP 可达探测，不解析账密、不登录 MySQL。
MYSQL_PROBE_TARGETS=()
MYSQL_PARSE_ERROR=""
MYSQL_PARSE_WARNINGS=""
MYSQL_CONFIG_SELECTED=""
MYSQL_FILE_PARSE_REASON=""

_parse_mysql_targets_from_file() {
    local config_file="$1"
    MYSQL_PROBE_TARGETS=()
    MYSQL_FILE_PARSE_REASON=""
    if [[ ! -r "$config_file" ]]; then
        MYSQL_FILE_PARSE_REASON="配置文件不存在或不可读: ${config_file}"
        return 1
    fi

    local line remainder hostport host port target target_seen known found=0 invalid=0 valid=0 line_no=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((line_no += 1))
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" == *"jdbc:mysql://"* ]] || continue
        found=1

        remainder="${line#*jdbc:mysql://}"
        hostport="${remainder%%/*}"
        hostport="${hostport%%\?*}"
        hostport="${hostport%%\"*}"
        hostport="${hostport%%\'*}"
        hostport="${hostport//[[:space:]]/}"

        host="${hostport%%:*}"
        port="${hostport##*:}"
        [[ "$port" == "$hostport" || -z "$port" ]] && port="3306"
        if [[ -z "$host" || "$host" == *:* || ! "$port" =~ ^[0-9]+$ ]]; then
            log_warning "无法解析 ${config_file} 第${line_no}行的MySQL JDBC地址，请检查文件配置"
            MYSQL_PARSE_WARNINGS="${MYSQL_PARSE_WARNINGS:+${MYSQL_PARSE_WARNINGS};}${config_file}第${line_no}行JDBC地址损坏"
            invalid=1
            continue
        fi

        target="${host}:${port}"
        valid=1
        known=0
        for target_seen in "${MYSQL_PROBE_TARGETS[@]:-}"; do
            [[ "$target_seen" == "$target" ]] && known=1 && break
        done
        [[ $known -eq 1 ]] || MYSQL_PROBE_TARGETS+=("$target")
    done <"$config_file"

    if [[ $found -eq 0 ]]; then
        MYSQL_FILE_PARSE_REASON="${config_file} 中未找到 jdbc:mysql:// 地址"
        return 1
    elif [[ $valid -eq 0 || ${#MYSQL_PROBE_TARGETS[@]} -eq 0 ]]; then
        MYSQL_FILE_PARSE_REASON="${config_file} 中未解析到有效 MySQL 探测目标"
        return 1
    fi

    # 同一文件内只要存在有效目标就继续检测；损坏URL已逐行WARN，不得清除有效目标。
    if [[ $invalid -ne 0 ]]; then
        log_warning "${config_file} 中部分MySQL JDBC地址损坏，将使用其余有效地址继续检查"
    fi
    return 0
}

parse_mysql_targets() {
    local standard_reason legacy_reason
    MYSQL_PROBE_TARGETS=()
    MYSQL_PARSE_ERROR=""
    MYSQL_PARSE_WARNINGS=""
    MYSQL_CONFIG_SELECTED=""

    if _parse_mysql_targets_from_file "$APP_CONFIG_FILE"; then
        MYSQL_CONFIG_SELECTED="$APP_CONFIG_FILE"
        log_info "从标准配置 ${MYSQL_CONFIG_SELECTED} 解析到 ${#MYSQL_PROBE_TARGETS[@]} 个去重后的MySQL探测目标: ${MYSQL_PROBE_TARGETS[*]}"
        return 0
    fi
    standard_reason="$MYSQL_FILE_PARSE_REASON"
    log_warning "${standard_reason}，尝试回退历史配置 ${LEGACY_APP_CONFIG_FILE}"

    if _parse_mysql_targets_from_file "$LEGACY_APP_CONFIG_FILE"; then
        MYSQL_CONFIG_SELECTED="$LEGACY_APP_CONFIG_FILE"
        log_warning "已回退历史配置 ${MYSQL_CONFIG_SELECTED} 获取MySQL测试目标"
        log_info "从历史配置解析到 ${#MYSQL_PROBE_TARGETS[@]} 个去重后的MySQL探测目标: ${MYSQL_PROBE_TARGETS[*]}"
        return 0
    fi
    legacy_reason="$MYSQL_FILE_PARSE_REASON"
    MYSQL_PARSE_ERROR="标准配置解析失败(${standard_reason})；历史配置解析失败(${legacy_reason})；无法解析MySQL地址，请确认后自行测试MySQL地址"
    log_warning "$MYSQL_PARSE_ERROR"
    return 1
}

# ==================== 混合部署: Pod -> 集群内 MySQL TCP 连通性 ====================
# 复用就绪 nginx Pod，以 curl 的 remote_ip/remote_port 确认三次握手。
# 只验"网络+端口可达"(安全组/路由是否放行), 不登录、不依赖 mysql 客户端。
MYSQL_PROBE_FAILURE_REASON=""
_run_kubectl_exec_with_timeout() {
    local timeout_seconds="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout --signal=TERM "${timeout_seconds}s" kubectl exec "$@"
    else
        kubectl --request-timeout="${timeout_seconds}s" exec "$@"
    fi
}

_mysql_curl_connect() {
    local host="$1" port="$2"
    _run_kubectl_exec_with_timeout "$MYSQL_KUBECTL_EXEC_TIMEOUT" \
        "$POD_NAME" -n "$NAMESPACE" -- \
        curl --noproxy '*' --connect-timeout 5 --max-time 5 --silent --show-error --output /dev/null \
        --write-out 'remote_ip=%{remote_ip};remote_port=%{remote_port};time_connect=%{time_connect}' \
        "http://${host}:${port}/"
}

_mysql_tcp_connected() {
    local result="$1" expected_port="$2" remote_ip remote_port
    [[ "$result" =~ remote_ip=([^;[:space:]]*) ]] || return 1
    remote_ip="${BASH_REMATCH[1]}"
    [[ "$result" =~ remote_port=([0-9]+) ]] || return 1
    remote_port="${BASH_REMATCH[1]}"
    [[ -n "$remote_ip" && "$remote_port" == "$expected_port" ]]
}

_mysql_time_connect() {
    local result="$1"
    if [[ "$result" =~ time_connect=([0-9]+(\.[0-9]+)?) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

capture_mysql_probe_diagnostics() {
    local pool="$1" mysql_target="$2" initial_rc="${3:-}" host="${2%:*}" port="${2##*:}"
    local artifact stdout_file stderr_file curl_command rc_curl rc_resolv rc_hosts rc_getent rc_tcp tcp_result tcp_time probe_file
    local getent_available=0
    _ensure_artifact_dir
    artifact="${ARTIFACT_DIR}/mysql_probe_${pool//[^A-Za-z0-9_.-]/_}_${host//[^A-Za-z0-9_.-]/_}_${port}_${RUN_TS}_${RANDOM}.txt"
    stdout_file="${artifact}.stdout"
    stderr_file="${artifact}.stderr"
    curl_command="curl --noproxy '*' --connect-timeout 5 --max-time 5 --silent --show-error --output /dev/null --write-out 'remote_ip=%{remote_ip};remote_port=%{remote_port};time_connect=%{time_connect}' http://${host}:${port}/"
    { printf 'pool=%s\npod=%s\nnamespace=%s\ntarget=%s\nraw_curl_command=%s\n' "$pool" "$POD_NAME" "$NAMESPACE" "$mysql_target" "$curl_command"; } >"$artifact"
    if [[ "$initial_rc" == 124 || "$initial_rc" == 137 ]]; then
        {
            printf '\n[initial kubectl exec]\nexit_code=%s\n' "$initial_rc"
            printf 'kubectl exec stream exceeded %ss; skipped repeated exec diagnostics\n' "$MYSQL_KUBECTL_EXEC_TIMEOUT"
            printf '\n[pod]\n'
            kubectl --request-timeout=10s get pod "$POD_NAME" -n "$NAMESPACE" -o yaml 2>&1 || true
            printf '\n[pod describe]\n'
            kubectl --request-timeout=10s describe pod "$POD_NAME" -n "$NAMESPACE" 2>&1 || true
        } >>"$artifact"
        MYSQL_PROBE_FAILURE_REASON="kubectl exec 超过${MYSQL_KUBECTL_EXEC_TIMEOUT}秒未完成，已强制终止（请检查API Server到探测Pod的exec通道）"
        MYSQL_PROBE_DIAGNOSTIC_ARTIFACT="$artifact"
        return 0
    fi
    if _run_kubectl_exec_with_timeout "$MYSQL_KUBECTL_EXEC_TIMEOUT" "$POD_NAME" -n "$NAMESPACE" -- sh -c 'command -v curl' >"$stdout_file" 2>"$stderr_file"; then rc_curl=0; else rc_curl=$?; fi
    {
        printf '\n[command -v curl]\nexit_code=%s\nstdout:\n' "$rc_curl"
        cat "$stdout_file"
        printf 'stderr:\n'
        cat "$stderr_file"
    } >>"$artifact"
    for probe_file in '/etc/resolv.conf' '/etc/hosts'; do
        if _run_kubectl_exec_with_timeout "$MYSQL_KUBECTL_EXEC_TIMEOUT" "$POD_NAME" -n "$NAMESPACE" -- sh -c "cat $probe_file" >"$stdout_file" 2>"$stderr_file"; then rc_resolv=0; else rc_resolv=$?; fi
        {
            printf '\n[%s]\nexit_code=%s\nstdout:\n' "$probe_file" "$rc_resolv"
            cat "$stdout_file"
            printf 'stderr:\n'
            cat "$stderr_file"
        } >>"$artifact"
    done
    if _run_kubectl_exec_with_timeout "$MYSQL_KUBECTL_EXEC_TIMEOUT" "$POD_NAME" -n "$NAMESPACE" -- sh -c 'command -v getent' >"$stdout_file" 2>"$stderr_file"; then getent_available=1; fi
    if [[ $getent_available -eq 1 ]]; then
        _run_kubectl_exec_with_timeout "$MYSQL_KUBECTL_EXEC_TIMEOUT" "$POD_NAME" -n "$NAMESPACE" -- getent hosts "$host" >>"$artifact" 2>&1 || true
    fi
    if _mysql_curl_connect "$host" "$port" >"$stdout_file" 2>"$stderr_file"; then rc_tcp=0; else rc_tcp=$?; fi
    tcp_result=$(<"$stdout_file")
    tcp_time=$(_mysql_time_connect "$tcp_result" 2>/dev/null || true)
    {
        printf '\n[curl TCP result]\nexit_code=%s\ntime_connect=%s\nstdout:\n' "$rc_tcp" "$tcp_time"
        cat "$stdout_file"
        printf 'stderr:\n'
        cat "$stderr_file"
    } >>"$artifact"
    rm -f "$stdout_file" "$stderr_file"
    if _mysql_tcp_connected "$tcp_result" "$port"; then
        MYSQL_PROBE_FAILURE_REASON='curl 诊断复测已确认TCP连接成功'
        MYSQL_PROBE_DIAGNOSTIC_ARTIFACT="$artifact"
        return 0
    fi
    case "$rc_tcp" in
    124 | 137) MYSQL_PROBE_FAILURE_REASON="kubectl exec 超过${MYSQL_KUBECTL_EXEC_TIMEOUT}秒未完成，已强制终止（请检查API Server到探测Pod的exec通道）" ;;
    127) MYSQL_PROBE_FAILURE_REASON='Pod 内缺少 curl，无法执行 TCP 探测' ;;
    6) MYSQL_PROBE_FAILURE_REASON='Pod DNS 无法解析 MySQL 主机名' ;;
    2) MYSQL_PROBE_FAILURE_REASON='curl 工具或协议参数异常' ;;
    7) MYSQL_PROBE_FAILURE_REASON='TCP 探测失败（请结合诊断物料确认路由、安全组、监听端口）' ;;
    28) MYSQL_PROBE_FAILURE_REASON='TCP 探测超时或未建立连接' ;;
    0) MYSQL_PROBE_FAILURE_REASON='curl 未返回已连接的远端地址' ;;
    *) MYSQL_PROBE_FAILURE_REASON="curl 执行异常（exit=${rc_tcp}，详见诊断物料）" ;;
    esac
    MYSQL_PROBE_DIAGNOSTIC_ARTIFACT="$artifact"
}

test_pod_to_mysql_connectivity() {
    local mysql_target="$1" pool="${2:-unknown}" host="${1%:*}" port="${1##*:}" out rc
    log_info "从探测Pod ${POD_NAME} 发起MySQL TCP检查: ${mysql_target}（单次最长${MYSQL_KUBECTL_EXEC_TIMEOUT}秒）"
    if out=$(_mysql_curl_connect "$host" "$port" 2>/dev/null); then rc=0; else rc=$?; fi
    if _mysql_tcp_connected "$out" "$port"; then
        [[ $rc -ne 0 ]] && log_info "MySQL TCP握手已建立；curl因MySQL非HTTP协议退出(exit=${rc})，按连接成功计"
        log_success "测试Pod访问集群内MySQL正常(TCP ${mysql_target} 可达)"
        return 0
    fi
    log_warning "MySQL首次TCP探测未通过(exit=${rc})，开始采集有超时保护的诊断物料"
    capture_mysql_probe_diagnostics "$pool" "$mysql_target" "$rc"
    log_error "错误：Pod无法连通集群内MySQL(${mysql_target})：${MYSQL_PROBE_FAILURE_REASON}"
    log_error "诊断物料已保存至: ${MYSQL_PROBE_DIAGNOSTIC_ARTIFACT}"
    return 1
}

# ==================== 混合部署: Pod -> MySQL 所在云主机延迟 ====================
test_pod_to_host_latency() {
    local mysql_target="$1" host="${1%:*}" port="${1##*:}" out sample_ms total=0 ok=0 i
    log_step "Pod访问集群内云主机网络延迟检查"
    for ((i = 0; i < HOST_LATENCY_SAMPLES; i++)); do
        out=$(_mysql_curl_connect "$host" "$port" 2>/dev/null) || :
        if _mysql_tcp_connected "$out" "$port"; then
            sample_ms=$(_mysql_time_connect "$out" 2>/dev/null || true)
            [[ "$sample_ms" =~ ^[0-9]+(\.[0-9]+)?$ ]] || continue
            sample_ms=$(awk -v seconds="$sample_ms" 'BEGIN { printf "%d", seconds * 1000 }')
            total=$((total + sample_ms))
            ok=$((ok + 1))
        fi
    done
    if [[ $ok -eq 0 ]]; then
        HOST_LATENCY_LAST_MS=-1
        return 1
    fi
    HOST_LATENCY_LAST_MS=$((total / ok))
    [[ $HOST_LATENCY_LAST_MS -lt $HOST_LATENCY_THRESHOLD_MS ]]
}

# 连通失败时复用诊断物料，禁止再执行延迟采样。
run_mysql_latency_gate() {
    local pname="$1" mysql_target="$2"
    if test_pod_to_mysql_connectivity "$mysql_target" "$pname"; then
        ((lat_total++))
        if test_pod_to_host_latency "$mysql_target"; then
            lat_detail="${lat_detail} ${pname}->${mysql_target}:${HOST_LATENCY_LAST_MS}ms"
            log_success "节点池[${pname}]Pod访问集群内云主机延迟正常: ${mysql_target} ${HOST_LATENCY_LAST_MS}ms (<${HOST_LATENCY_THRESHOLD_MS}ms)"
        else
            ((lat_fail++))
            lat_failed_pools="${lat_failed_pools} ${pname}->${mysql_target}(${HOST_LATENCY_LAST_MS}ms)"
            log_error "节点池[${pname}]Pod访问集群内云主机延迟异常: ${mysql_target} ${HOST_LATENCY_LAST_MS}ms (阈值<${HOST_LATENCY_THRESHOLD_MS}ms)"
        fi
    else
        ((mysql_fail++))
        mysql_failed_pools="${mysql_failed_pools} ${pname}->${mysql_target}"
        lat_skipped_detail="${lat_skipped_detail} ${pname}->${mysql_target}:未执行（复用连通性失败诊断）"
    fi
}

# ==================== 遍历每个就绪节点池做双向网络连通性测试 ====================
# 用 pod_deploy_check 记录的各就绪池 Pod(PROBE_READY_POOLS / PROBE_POD_NAME / PROBE_POD_IP),
# 逐池设置全局 POD_NAME/POD_IP 后复用既有 iptables 放行 + 双向连通性检查。
# 不抽样: 每个节点池内启动的 Pod 都要验证与本地主机网络互通。完成后统一清理探测资源。
run_network_checks_per_pool() {
    if [[ -z "${PROBE_READY_POOLS// /}" ]]; then
        log_warning "无任何就绪探测Pod，跳过网络连通性测试"
        _clean_probe_deployments
        record_result "Pod访问数数公网仓库连通性" "SKIP" "无就绪节点池可供测试"
        record_result "本地服务器访问Pod网络连通性" "SKIP" "无就绪节点池可供测试"
        record_result "本地服务器访问Kubernetes Service连通性" "SKIP" "无就绪节点池可供测试"
        record_result "Pod访问本地服务器网络连通性" "SKIP" "无就绪节点池可供测试"
        record_result "Pod访问集群内MySQL连通性" "SKIP" "无就绪节点池可供测试"
        record_result "Pod访问集群内云主机延迟(<50ms)" "SKIP" "无就绪节点池可供测试"
        return 0
    fi

    # 每个就绪节点池的探测Pod都必须通过严格HTTPS访问两个业务制品仓库。
    # 失败只登记本检查项，不提前中断其余网络诊断，确保一次运行收集完整证据。
    run_standard_public_repository_checks || true

    # 混合部署探测目标(集群外置 MySQL)解析一次, 供所有就绪池复用。
    # 所有非注释 JDBC MySQL 地址都必须可解析；任一配置异常即两项均 FAIL。
    local mysql_ready=1
    parse_mysql_targets || mysql_ready=0

    local pname
    local l2p_total=0 l2p_fail=0 l2s_total=0 l2s_fail=0 p2l_total=0 p2l_fail=0
    local l2p_failed_pools="" l2s_failed_pools="" p2l_failed_pools=""
    local mysql_total=0 mysql_fail=0 lat_total=0 lat_fail=0
    local mysql_failed_pools="" lat_failed_pools="" lat_detail="" lat_skipped_detail=""
    local mysql_target
    for pname in $PROBE_READY_POOLS; do
        POD_NAME="${PROBE_POD_NAME[$pname]}"
        POD_IP="${PROBE_POD_IP[$pname]}"
        if [[ -z "$POD_NAME" || -z "$POD_IP" ]]; then
            log_warning "节点池[${pname}]缺少就绪Pod信息，跳过其网络测试"
            continue
        fi
        log_section "节点池[${pname}] 网络连通性测试 (Pod: ${POD_NAME} / ${POD_IP})"

        ((l2p_total++))
        test_localhost_to_pod_connectivity || {
            ((l2p_fail++))
            l2p_failed_pools="${l2p_failed_pools} ${pname}"
        }

        ((l2s_total++))
        test_localhost_to_service_connectivity "$pname" || {
            ((l2s_fail++))
            l2s_failed_pools="${l2s_failed_pools} ${pname}"
        }

        # Pod -> 本地服务器仍依赖本机对Pod网段的iptables放行，保持既有实施口径。
        ensure_iptables_for_pod_cidr
        ((p2l_total++))
        test_pod_to_localhost_connectivity || {
            ((p2l_fail++))
            p2l_failed_pools="${p2l_failed_pools} ${pname}"
        }

        # 混合部署两项: 每个就绪节点池均探测所有去重后的 MySQL 目标。
        if [[ $mysql_ready -eq 1 ]]; then
            for mysql_target in "${MYSQL_PROBE_TARGETS[@]}"; do
                ((mysql_total++))
                run_mysql_latency_gate "$pname" "$mysql_target"
            done
        fi
    done

    # 逐方向聚合各池结果登记: 全通过=PASS, 部分失败=FAIL(列出失败池)
    if [[ $l2p_total -eq 0 ]]; then
        record_result "本地服务器访问Pod网络连通性" "SKIP" "无可测试的就绪Pod"
    elif [[ $l2p_fail -eq 0 ]]; then
        record_result "本地服务器访问Pod网络连通性" "PASS" "${l2p_total}个就绪节点池均连通"
    else
        record_result "本地服务器访问Pod网络连通性" "WARN" "${l2p_fail}/${l2p_total}个节点池无法直连Pod IP:${l2p_failed_pools# }；此为兼容性关注项，请以Kubernetes Service连通性结果为准"
    fi
    if [[ $l2s_total -eq 0 ]]; then
        record_result "本地服务器访问Kubernetes Service连通性" "SKIP" "无可测试的就绪Pod"
    elif [[ $l2s_fail -eq 0 ]]; then
        record_result "本地服务器访问Kubernetes Service连通性" "PASS" "${l2s_total}个就绪节点池均可经NodePort Service访问"
    else
        record_result "本地服务器访问Kubernetes Service连通性" "FAIL" "${l2s_fail}/${l2s_total}个节点池Service不通:${l2s_failed_pools# }(请检查NodePort范围、安全组、节点路由和Service Endpoint)"
    fi
    if [[ $p2l_total -eq 0 ]]; then
        record_result "Pod访问本地服务器网络连通性" "SKIP" "无可测试的就绪Pod"
    elif [[ $p2l_fail -eq 0 ]]; then
        record_result "Pod访问本地服务器网络连通性" "PASS" "${p2l_total}个就绪节点池均连通"
    else
        record_result "Pod访问本地服务器网络连通性" "FAIL" "${p2l_fail}/${p2l_total}个节点池不通:${p2l_failed_pools# }(疑似安全组/iptables拦截)"
    fi

    # 混合部署两项聚合: JDBC MySQL 目标未解析属于配置缺陷，必须 FAIL。
    if [[ $mysql_ready -eq 0 ]]; then
        record_result "Pod访问集群内MySQL连通性" "FAIL" "MySQL JDBC探测目标解析失败: ${MYSQL_PARSE_ERROR}"
        record_result "Pod访问集群内云主机延迟(<${HOST_LATENCY_THRESHOLD_MS}ms)" "FAIL" "MySQL JDBC探测目标解析失败，未执行延迟探测"
    else
        if [[ $mysql_total -eq 0 ]]; then
            record_result "Pod访问集群内MySQL连通性" "SKIP" "无可测试的就绪Pod"
        elif [[ $mysql_fail -eq 0 ]]; then
            record_result "Pod访问集群内MySQL连通性" "PASS" "${mysql_total}个节点池×MySQL目标组合均连通: ${MYSQL_PROBE_TARGETS[*]}"
        else
            record_result "Pod访问集群内MySQL连通性" "FAIL" "${mysql_fail}/${mysql_total}个节点池×MySQL目标组合不通:${mysql_failed_pools# }(请检查Pod DNS、路由及安全组)"
        fi
        if [[ $lat_total -eq 0 ]]; then
            record_result "Pod访问集群内云主机延迟(<${HOST_LATENCY_THRESHOLD_MS}ms)" "SKIP" "无TCP连通的节点池×MySQL目标组合:${lat_skipped_detail# }"
        elif [[ $lat_fail -eq 0 ]]; then
            record_result "Pod访问集群内云主机延迟(<${HOST_LATENCY_THRESHOLD_MS}ms)" "PASS" "${lat_total}个节点池×MySQL目标组合均达标:${lat_detail# }${lat_skipped_detail:+；跳过:${lat_skipped_detail# }}"
        else
            record_result "Pod访问集群内云主机延迟(<${HOST_LATENCY_THRESHOLD_MS}ms)" "FAIL" "${lat_fail}/${lat_total}个节点池延迟超标或不可达:${lat_failed_pools# }(疑似跨可用区/跨域错配)"
        fi
    fi

    # iptables 持久化提醒: 若探测期间发现 Pod 网段与本机不在同一/8(已本机临时放行),
    # 以黄色关注项提示在 install.properties 持久化 cloud.intranet.segment。
    if [[ -n "$IPTABLES_PERSIST_CIDR" ]]; then
        record_result "Pod网段iptables放行(install.properties持久化)" "WARN" \
            "Pod IP(${IPTABLES_PERSIST_POD_IP})与本机IP(${IPTABLES_PERSIST_LOCAL_IP})不在同一/8网段，建议将 cloud.intranet.segment=${IPTABLES_PERSIST_CIDR} 持久化到 install.properties 确保全集群内网放行"
    fi

    log_info "清理探测Deployment/Service(本轮可能拉起的弹性节点将由autoscaler按平台策略缩容，请关注计费窗口)..."
    _clean_probe_deployments
}

# ==================== 清理测试资源 ====================
clean_check_resource() {
    log_step "清理测试资源"
    local deployment_name="nginx-test"

    kubectl scale deployment ${deployment_name} -n $NAMESPACE --replicas=0 &>/dev/null
    sleep 3

    kubectl delete deployment ${deployment_name} -n $NAMESPACE --wait=true --grace-period=30 &>/dev/null
    kubectl delete rs -n $NAMESPACE -l app=${deployment_name} --ignore-not-found --wait=true &>/dev/null
    kubectl delete pods -n $NAMESPACE -l app=${deployment_name} --force --grace-period=0 &>/dev/null

    if kubectl get deployment ${deployment_name} -n $NAMESPACE &>/dev/null; then
        log_error "deployment删除失败，手动清理: kubectl delete deployment ${deployment_name} -n $NAMESPACE"
    else
        log_success "测试资源已清理(deployment已删除)"
    fi
}

# ==================== 云平台检测函数 ====================
detect_cloud_platform() {
    log_step "K8S所属环境检查"

    # 判定对象是 kubeconfig 指向的 K8S 集群, 而非脚本执行的宿主机:二者一般同环境,
    # 但宿主机 dmidecode 误判(如火山 VKE 宿主机报 ByteDance->旧逻辑落到 kvm)、或自建集群
    # 跑在云主机上时都会错。故以 K8S 集群侧信号为主判据, dmidecode 仅作底层基础设施信息展示。
    #
    # 判据顺序(六云实测命中率: 节点标签 6/6 > gitVersion 5/6 > providerID 4/6):
    #   ① 节点标签厂商域名(主) ② serverVersion.gitVersion 厂商后缀 ③ providerID scheme(末层兜底)
    #   三层云厂商信号全缺 -> 判 baremetal(自建, 含跑在云主机上的 te-k8s+longhorn 集群),
    #   不回退 dmidecode 猜底层云(否则自建会被误判成底层云, 错建云盘 SC)。
    # 性能: 全部取单节点 .items[0], 不全量 dump 所有节点标签。
    local cloud_provider="unknown"

    # jq 用于解析 ② gitVersion; dmidecode 用于底层基础设施信息。缺失不阻断(②会自然跳过)。
    for pkg in jq dmidecode; do
        command -v "$pkg" &>/dev/null || yum -y install "$pkg" &>/dev/null
    done

    # —— ① 节点标签厂商域名(主判据, 6/6) —— 匹配够具体防误伤(华为只认 cce, 标签里无 everest)
    local labels=$(kubectl get nodes -o jsonpath='{.items[0].metadata.labels}' 2>/dev/null)
    if echo "$labels" | grep -Eq 'volcengine\.com'; then
        cloud_provider="volcengine"
    elif echo "$labels" | grep -Eq 'alibabacloud|aliyun'; then
        cloud_provider="alibaba"
    elif echo "$labels" | grep -Eq 'cloud\.tencent\.com|qcloud|eks\.tke\.cloud\.tencent\.com'; then
        cloud_provider="tencent"
    elif echo "$labels" | grep -Eq 'cce\.cloud\.com|huaweicloud'; then
        cloud_provider="huawei"
    elif echo "$labels" | grep -Eq 'amazonaws|cloud-provider-aws'; then
        cloud_provider="aws"
    elif echo "$labels" | grep -Eq 'cloud\.google\.com'; then
        cloud_provider="google"
    fi
    [[ "$cloud_provider" != "unknown" ]] && log_info "K8S节点标签厂商域名命中: ${cloud_provider}"

    # —— ② serverVersion.gitVersion 厂商后缀(第二层, 5/6; 华为无厂商后缀靠①) ——
    if [[ "$cloud_provider" == "unknown" ]]; then
        local gitver=$(kubectl version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion' 2>/dev/null)
        case $gitver in
        *-vke.*) cloud_provider="volcengine" ;;
        *-aliyun.*) cloud_provider="alibaba" ;;
        *-tke.*) cloud_provider="tencent" ;;
        *-eks-*) cloud_provider="aws" ;;
        *-gke.*) cloud_provider="google" ;;
        esac
        [[ "$cloud_provider" != "unknown" ]] && log_info "  [第二层] serverVersion(${gitver}) 厂商后缀命中: ${cloud_provider}"
    fi

    # —— ③ providerID scheme(末层兜底, 4/6; 阿里/华为无 scheme 靠①②) ——
    if [[ "$cloud_provider" == "unknown" ]]; then
        local pid=$(kubectl get nodes -o jsonpath='{.items[0].spec.providerID}' 2>/dev/null)
        case $pid in
        volcengine://*) cloud_provider="volcengine" ;;
        qcloud://*) cloud_provider="tencent" ;;
        aws://*) cloud_provider="aws" ;;
        gce://*) cloud_provider="google" ;;
        azure://*) cloud_provider="azure" ;;
        esac
        [[ "$cloud_provider" != "unknown" ]] && log_info "  [末层] providerID(${pid}) 命中: ${cloud_provider}"
    fi

    # —— 三层云厂商信号全缺 -> 自建/物理机(走 local-path 分支), 不回退 dmidecode 猜底层云 ——
    if [[ "$cloud_provider" == "unknown" ]]; then
        local hostname=$(kubectl get nodes -o jsonpath='{.items[0].metadata.labels.kubernetes\.io/hostname}' 2>/dev/null)
        local annos=$(kubectl get nodes -o jsonpath='{.items[0].metadata.annotations}' 2>/dev/null)
        cloud_provider="baremetal"
        if echo "$hostname" | grep -q 'te-k8s' || echo "$annos" | grep -q 'longhorn\.io'; then
            log_info "  未命中任何云厂商信号, 但节点名含 te-k8s / 驱动含 longhorn -> 判定为自建 K8S(baremetal)"
        else
            log_info "  未命中任何云厂商信号 -> 判定为物理机/自建(baremetal)"
        fi
    fi

    # —— dmidecode 仅作底层基础设施信息(不参与裁决), 失败不影响 ——
    if command -v dmidecode &>/dev/null || [[ -x /usr/sbin/dmidecode ]]; then
        local manufacturer=$(/usr/sbin/dmidecode -q 2>/dev/null | grep "Manufacturer" | head -1 |
            awk -F'[:]' '{print $2}' | sed 's/^ //g')
        [[ -n "$manufacturer" ]] && log_info "宿主机制造商: ${manufacturer}"
    fi

    log_info "检测到k8s所属环境: ${BOLD}${cloud_provider}${NC}"
    echo "$cloud_provider"
}

# 阿里/腾讯仅凭虚拟节点强指纹分流；其他云以及无虚拟节点场景保持既有标准检查逻辑。
detect_serverless_mode() {
    local platform="$1" node meta tencent_zone virtual_nodes=0 standard_nodes=0
    SERVERLESS_MODE="Standard"
    SERVERLESS_DOMAINS=()
    STANDARD_NODES=()
    STANDARD_NODE_COUNT=0
    case "$platform" in
    alibaba | tencent) ;;
    *) return 0 ;;
    esac

    local nodes
    nodes=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null) || nodes=""
    [[ -n "$nodes" ]] || {
        log_error "未发现Node，无法判断Serverless/Standard/Hybrid服务模式"
        return 1
    }
    for node in $nodes; do
        meta=$(kubectl get node "$node" -o yaml 2>/dev/null) || {
            log_error "无法读取Node ${node} 元数据，拒绝猜测服务模式"
            return 1
        }
        case "$platform" in
        tencent)
            if grep -qE 'node.kubernetes.io/instance-type: eklet|eks.tke.cloud.tencent.com/' <<<"$meta"; then
                ((virtual_nodes++))
                tencent_zone=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.eks\.tke\.cloud\.tencent\.com/zone-name}' 2>/dev/null)
                [[ -n "$tencent_zone" ]] || tencent_zone=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null)
                SERVERLESS_DOMAINS+=("${node}|tencent|${tencent_zone}|$(kubectl get node "$node" -o jsonpath='{.metadata.labels.eks\.tke\.cloud\.tencent\.com/subnet-id}' 2>/dev/null)|eks.tke.cloud.tencent.com/eklet")
            else
                ((standard_nodes++))
                STANDARD_NODES+=("$node")
            fi
            ;;
        alibaba)
            if grep -q 'type: virtual-kubelet' <<<"$meta" && grep -qE 'alibabacloud.com/|service.alibabacloud.com/|vk.alpha.alibabacloud.com/' <<<"$meta"; then
                ((virtual_nodes++))
                SERVERLESS_DOMAINS+=("${node}|alibaba|$(kubectl get node "$node" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}' 2>/dev/null)||virtual-kubelet.io/provider")
            else
                ((standard_nodes++))
                STANDARD_NODES+=("$node")
            fi
            ;;
        esac
    done
    if ((virtual_nodes == 0)); then
        SERVERLESS_MODE="Standard"
    elif ((standard_nodes == 0)); then
        SERVERLESS_MODE="Serverless"
    else
        SERVERLESS_MODE="Hybrid"
    fi
    STANDARD_NODE_COUNT=$standard_nodes
    log_info "K8S服务模式识别: ${SERVERLESS_MODE}; Serverless虚拟节点:${virtual_nodes}; 标准节点:${standard_nodes}"
}

get_standard_node_names() {
    if [[ "$SERVERLESS_MODE" == "Hybrid" ]]; then
        printf '%s\n' "${STANDARD_NODES[@]}"
    else
        kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
    fi
}

count_ready_standard_nodes() {
    local node ready unsched count=0
    for node in $(get_standard_node_names); do
        ready=$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
        unsched=$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)
        [[ "$ready" == True && "$unsched" != true ]] && ((count++))
    done
    printf '%s\n' "$count"
}

serverless_make_probe_id() {
    local kind="$1" scope="$2" kind_safe scope_hash suffix
    kind_safe="$(printf '%s' "$kind" | tr -c 'a-z0-9-' '-')"
    scope_hash="$(printf '%s' "$scope" | cksum | awk '{print $1}')"
    suffix="${PROBE_ID_SUFFIX:-$(date +'%H%M%S')-$$}"
    printf 'sl-%s-%s-%s\n' "$kind_safe" "$scope_hash" "$suffix"
}

serverless_build_tolerations() {
    local domain_record="$1" indent="${2:-2}" node vendor zone subnet taint key="" pad
    IFS='|' read -r node vendor zone subnet taint <<<"$domain_record"
    case "$vendor" in
    tencent) key="eks.tke.cloud.tencent.com/eklet" ;;
    alibaba)
        if kubectl get node "$node" -o jsonpath='{.spec.taints[?(@.key=="virtual-kubelet.io/provider")].effect}' 2>/dev/null | grep -qx NoSchedule; then
            key="virtual-kubelet.io/provider"
        fi
        ;;
    esac
    [[ -n "$key" ]] || return 0
    printf -v pad '%*s' "$indent" ''
    printf '%stolerations:\n%s- key: %s\n%s  operator: Exists\n%s  effect: NoSchedule\n' "$pad" "$pad" "$key" "$pad" "$pad"
}

serverless_record_result() {
    local name="$1" status="$2" detail="${3:-}"
    case "$status" in
    PASS) log_success "$detail" ;;
    WARN) log_warning "$detail" ;;
    FAIL) log_error "$detail" ;;
    SKIP) log_info "跳过：${detail}" ;;
    *) log_info "${status}: ${detail}" ;;
    esac
    record_result "$name" "$status" "$detail"
}

serverless_log_wait_progress() {
    local resource="$1" state="$2" elapsed="$3" timeout="$4"
    log_info "等待${resource}就绪：当前状态=${state:-未创建}，已等待${elapsed}/${timeout}秒"
}

serverless_check_domain_health() {
    local record="$1" node vendor zone subnet taint state ready network unsched ips
    IFS='|' read -r node vendor zone subnet taint <<<"$record"
    state=$(kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}|{.status.conditions[?(@.type=="NetworkUnavailable")].status}|{.spec.unschedulable}' 2>/dev/null)
    IFS='|' read -r ready network unsched <<<"$state"
    [[ "$ready" == True && "$network" == False && "$unsched" != true ]] || {
        serverless_record_result "Serverless/虚拟节点健康(${node})" "FAIL" "Ready/网络/Cordon门槛未通过"
        return 1
    }
    if [[ "$vendor" == tencent ]]; then
        ips=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.eks\.tke\.cloud\.tencent\.com/available-ip-count}' 2>/dev/null)
        [[ "$ips" =~ ^[1-9][0-9]*$ ]] || {
            serverless_record_result "Serverless/虚拟节点健康(${node})" "FAIL" "腾讯EKlet子网可用IP不足或缺失: ${ips:-空}"
            return 1
        }
    fi
    serverless_record_result "Serverless/虚拟节点健康(${node})" "PASS" "zone=${zone:-未知}; subnet=${subnet:-不适用}; 调度前置通过"
}

TENCENT_IMC_STATUS="missing"
TENCENT_IMC_DETAIL=""
inspect_tencent_imc_operator() {
    local imc_deploy
    TENCENT_IMC_STATUS="missing"
    TENCENT_IMC_DETAIL="未检测到imc-operator插件"
    imc_deploy=$(kubectl get deployment -n kube-system --no-headers 2>/dev/null | awk 'tolower($1) ~ /imc/ {print $1; exit}')
    [[ -n "$imc_deploy" ]] || return 1
    if [[ "$(kubectl get deployment -n kube-system "$imc_deploy" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" == "True" ]]; then
        TENCENT_IMC_STATUS="available"
        TENCENT_IMC_DETAIL="imc-operator插件运行正常 (deployment: ${imc_deploy})"
        return 0
    fi
    TENCENT_IMC_STATUS="unavailable"
    TENCENT_IMC_DETAIL="imc-operator插件状态异常 (deployment: ${imc_deploy})"
    return 1
}

serverless_check_platform_features() {
    case "$cloud_platform" in
    tencent)
        if inspect_tencent_imc_operator; then
            serverless_record_result "Serverless/腾讯云平台特性检查" "PASS" "$TENCENT_IMC_DETAIL"
        else
            serverless_record_result "Serverless/腾讯云平台特性检查" "WARN" "${TENCENT_IMC_DETAIL}；腾讯云生产环境建议安装并确保Available=True"
        fi
        ;;
    aws)
        serverless_record_result "Serverless/AWS平台特性检查" "SKIP" "Serverless 模式不执行节点组创建或检查流程"
        ;;
    *) serverless_record_result "Serverless/平台特性检查" "SKIP" "${cloud_platform} 无额外 Serverless 平台检查项" ;;
    esac
}

serverless_wait_for_pod_ready() {
    local selector="$1" pod phase pvc_phase pvc_name waiting_reason pod_desc started=$SECONDS elapsed=0 last_report=-30 deadline=$((SECONDS + PROBE_TIMEOUT))
    SERVERLESS_READY_POD=""
    SERVERLESS_WAIT_REASON=""
    while ((SECONDS < deadline)); do
        pod="$(kubectl get pod -n "$NAMESPACE" -l "$selector" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        phase="$(kubectl get pod -n "$NAMESPACE" -l "$selector" -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)"
        if [[ "$selector" == storage-probe=* ]]; then
            pvc_name="${selector#storage-probe=}"
            pvc_phase="$(kubectl get pvc -n "$NAMESPACE" "$pvc_name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
            phase="Pod:${phase:-未创建}; PVC:${pvc_phase:-未创建}"
        fi
        if [[ -n "$pod" ]] && kubectl get pod -n "$NAMESPACE" "$pod" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null | grep -qx true; then
            SERVERLESS_READY_POD="$pod"
            return 0
        fi
        if [[ -n "$pod" ]]; then
            waiting_reason="$(kubectl get pod -n "$NAMESPACE" "$pod" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
            case "$waiting_reason" in
            ErrImagePull | ImagePullBackOff)
                SERVERLESS_WAIT_REASON="image-pull-failed"
                log_error "$IMAGE_PULL_FAIL_HINT"
                break
                ;;
            CrashLoopBackOff | CreateContainerConfigError | CreateContainerError | RunContainerError)
                SERVERLESS_WAIT_REASON="container-start-failed"
                break
                ;;
            esac
        fi
        elapsed=$((SECONDS - started))
        if ((elapsed == 0 || elapsed - last_report >= 30)); then
            serverless_log_wait_progress "探测Pod(${selector})" "${phase:-未创建}" "$elapsed" "$PROBE_TIMEOUT"
            last_report=$elapsed
        fi
        sleep 3
    done
    _ensure_artifact_dir
    kubectl get pod -n "$NAMESPACE" -l "$selector" -o yaml >"$ARTIFACT_DIR/${selector//[=,]/_}-pods.yaml" 2>/dev/null || true
    if [[ -n "${pod:-}" ]]; then
        pod_desc="$(kubectl describe pod -n "$NAMESPACE" "$pod" 2>&1 || true)"
        printf '%s\n' "$pod_desc" >"$ARTIFACT_DIR/${pod}.describe.txt"
        if [[ -z "$SERVERLESS_WAIT_REASON" ]]; then
            if grep -qiE 'FailedMount|FailedAttachVolume' <<<"$pod_desc"; then
                SERVERLESS_WAIT_REASON="mount-failed"
            else
                SERVERLESS_WAIT_REASON="$(_classify_probe_failure "$waiting_reason" "$pod_desc")"
            fi
        fi
    fi
    [[ -n "$SERVERLESS_WAIT_REASON" ]] || SERVERLESS_WAIT_REASON="timeout-unknown"
    log_info "等待探测 Pod 就绪失败（最后状态: ${phase:-未创建}；原因=${SERVERLESS_WAIT_REASON}）"
    return 1
}

serverless_probe_clusterip_service() {
    local pod="$1" service_host="$2"
    kubectl exec -n "$NAMESPACE" "$pod" -- sh -c '
if command -v wget >/dev/null 2>&1; then
    exec wget -S -T 10 -O /dev/null "$1"
elif command -v curl >/dev/null 2>&1; then
    exec curl -fsS --connect-timeout 10 -o /dev/null "$1"
fi
printf "PROBE_CLIENT_MISSING: neither wget nor curl exists in probe image\\n" >&2
exit 127
' sh "http://${service_host}"
}

serverless_capture_clusterip_diagnostics() {
    local pod="$1" service_host="$2" probe_output="$3" diagnostic_file
    _ensure_artifact_dir
    diagnostic_file="$ARTIFACT_DIR/clusterip-${PROBE_NAME}.diagnostics.txt"
    {
        printf '=== ClusterIP probe target ===\n%s\n\n' "$service_host"
        printf '=== Probe command output ===\n%s\n\n' "$probe_output"
        printf '=== Service ===\n'
        kubectl get service -n "$NAMESPACE" "$PROBE_NAME" -o yaml 2>&1
        printf '\n=== EndpointSlice ===\n'
        kubectl get endpointslice -n "$NAMESPACE" -l "kubernetes.io/service-name=${PROBE_NAME}" -o yaml 2>&1
        printf '\n=== Endpoints (compatibility API) ===\n'
        kubectl get endpoints -n "$NAMESPACE" "$PROBE_NAME" -o yaml 2>&1
        printf '\n=== Probe Pod ===\n'
        kubectl get pod -n "$NAMESPACE" "$pod" -o yaml 2>&1
    } >"$diagnostic_file"
    printf '%s' "$diagnostic_file"
}

serverless_apply_network_probe() {
    local domain_record="$1" node vendor zone subnet taint toleration_yaml manifest host_aliases
    IFS='|' read -r node vendor zone subnet taint <<<"$domain_record"
    PROBE_NAME="$(serverless_make_probe_id net "$node")"
    manifest="$ARTIFACT_DIR/${PROBE_NAME}.yaml"
    toleration_yaml="$(serverless_build_tolerations "$domain_record" 6)"
    host_aliases=$(build_probe_host_aliases)
    _ensure_artifact_dir
    cat >"$manifest" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${PROBE_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: serverless-avail-probe
    probe-run: ${PROBE_RUN_LABEL}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: serverless-avail-probe
      probe: ${PROBE_NAME}
  template:
    metadata:
      labels:
        app: serverless-avail-probe
        probe: ${PROBE_NAME}
        probe-run: ${PROBE_RUN_LABEL}
    spec:
${host_aliases}
      nodeSelector:
        kubernetes.io/hostname: ${node}
${toleration_yaml}
      containers:
      - name: nginx-probe
        image: ${SERVERLESS_PROBE_IMAGE}
        ports:
        - containerPort: 80
        readinessProbe:
          httpGet:
            path: /
            port: 80
          initialDelaySeconds: 3
          periodSeconds: 3
---
apiVersion: v1
kind: Service
metadata:
  name: ${PROBE_NAME}
  namespace: ${NAMESPACE}
  labels:
    app: serverless-avail-probe
    probe-run: ${PROBE_RUN_LABEL}
spec:
  type: ClusterIP
  selector:
    app: serverless-avail-probe
    probe: ${PROBE_NAME}
  ports:
  - port: 80
    targetPort: 80
EOF
    kubectl apply -f "$manifest" >/dev/null
}

serverless_check_network_readiness() {
    local domain_record="$1" node vendor zone subnet taint pod service_host mysql_target service_probe_output diagnostic_file
    local mysql_total=0 mysql_fail=0 old_pod_name="${POD_NAME:-}"
    IFS='|' read -r node vendor zone subnet taint <<<"$domain_record"
    log_info "创建指定Serverless虚拟节点探测Deployment与ClusterIP Service，目标节点=${node}"
    if ! serverless_apply_network_probe "$domain_record" || ! serverless_wait_for_pod_ready "probe=${PROBE_NAME}"; then
        serverless_record_result "Serverless/指定虚拟节点Pod部署启动(${node})" "FAIL" "指定Serverless虚拟节点的探测 Pod 未就绪"
        return 1
    fi
    pod="$SERVERLESS_READY_POD"
    serverless_record_result "Serverless/指定虚拟节点Pod部署启动(${node})" "PASS" "指定Serverless虚拟节点探测Pod已就绪"
    # Serverless每个调度域均独立验证两个公网仓库；失败后继续收集ClusterIP/MySQL诊断。
    run_serverless_public_repository_checks "$pod" "$node" || true
    log_step "Serverless Pod访问ClusterIP Service检查(${node})"
    service_host="${PROBE_NAME}.${NAMESPACE}.svc"
    if service_probe_output="$(serverless_probe_clusterip_service "$pod" "$service_host" 2>&1)"; then
        serverless_record_result "Serverless/Pod访问集群Service网络(${node})" "PASS" "Pod 可访问 ClusterIP Service"
    else
        diagnostic_file="$(serverless_capture_clusterip_diagnostics "$pod" "$service_host" "$service_probe_output")"
        if grep -qF 'PROBE_CLIENT_MISSING' <<<"$service_probe_output"; then
            serverless_record_result "Serverless/Pod访问集群Service网络(${node})" "WARN" "探测镜像缺少 wget/curl，未对 ClusterIP 数据面作失败结论；诊断: ${diagnostic_file}"
        else
            serverless_record_result "Serverless/Pod访问集群Service网络(${node})" "FAIL" "Pod 无法访问 ClusterIP Service；诊断: ${diagnostic_file}"
        fi
    fi
    log_step "Serverless Pod访问MySQL网络检查(${node})"
    if parse_mysql_targets; then
        POD_NAME="$pod"
        for mysql_target in "${MYSQL_PROBE_TARGETS[@]}"; do
            ((mysql_total += 1))
            test_pod_to_mysql_connectivity "$mysql_target" "serverless-${node}" || ((mysql_fail += 1))
        done
        POD_NAME="$old_pod_name"
        if [[ $mysql_fail -eq 0 ]]; then
            serverless_record_result "Serverless/Pod访问MySQL网络(${node})" "PASS" "${mysql_total}个MySQL目标均可TCP连通: ${MYSQL_PROBE_TARGETS[*]}；配置来源=${MYSQL_CONFIG_SELECTED}"
        else
            serverless_record_result "Serverless/Pod访问MySQL网络(${node})" "FAIL" "${mysql_fail}/${mysql_total}个MySQL目标无法TCP连通；配置来源=${MYSQL_CONFIG_SELECTED}"
        fi
    else
        POD_NAME="$old_pod_name"
        serverless_record_result "Serverless/Pod访问MySQL网络(${node})" "FAIL" "MySQL JDBC探测目标解析失败: ${MYSQL_PARSE_ERROR}"
    fi
}

serverless_ensure_storageclass() {
    local storage_class="$1" ensure_rc
    case "$storage_class" in
    te-disk)
        if ensure_storageclass "$cloud_platform"; then
            serverless_record_result "Serverless/StorageClass就绪检查(te-disk)" "PASS" "te-disk已按${cloud_platform}平台策略就绪"
            return 0
        else
            ensure_rc=$?
        fi
        if [[ $ensure_rc -eq 2 ]]; then
            serverless_record_result "Serverless/StorageClass就绪检查(te-disk)" "SKIP" "管理员未授权初始化te-disk；已保持原StorageClass不变"
            return 2
        fi
        serverless_record_result "Serverless/StorageClass就绪检查(te-disk)" "FAIL" "te-disk未按${cloud_platform}平台策略就绪"
        return 1
        ;;
    te-nfs)
        if ensure_nfs_storageclass "$cloud_platform" "Serverless/"; then
            case "$HUAWEI_TE_NFS_OUTCOME" in
            reused) serverless_record_result "Serverless/StorageClass就绪检查(te-nfs)" "WARN" "沿用非推荐te-nfs，继续端到端验证" ;;
            fallback) serverless_record_result "Serverless/StorageClass就绪检查(te-nfs)" "WARN" "推荐SC初始化未完成但同名te-nfs仍存在，继续端到端验证" ;;
            *) serverless_record_result "Serverless/StorageClass就绪检查(te-nfs)" "PASS" "te-nfs已按${cloud_platform}平台策略就绪" ;;
            esac
            return 0
        fi
        return 1
        ;;
    esac
    serverless_record_result "Serverless/StorageClass就绪检查(${storage_class})" "FAIL" "不支持的StorageClass检查目标"
    return 1
}

serverless_wait_reason_detail() {
    case "$SERVERLESS_WAIT_REASON" in
    image-pull-failed) printf '%s' "探测镜像拉取失败，存储端到端未完成验证" ;;
    container-start-failed) printf '%s' "探测容器启动失败，存储端到端未完成验证" ;;
    scheduling-failed | no-nodepool) printf '%s' "探测Pod无法调度到目标Serverless虚拟节点" ;;
    mount-failed) printf '%s' "PVC已供给但卷挂载失败" ;;
    *) printf '%s' "PVC供给、挂载或Pod就绪超时" ;;
    esac
}

serverless_verify_storage_e2e() {
    local storage_class="$1" access_mode="$2" domain_record="$3" node vendor zone subnet taint toleration_yaml pvc_name pod_name manifest marker
    IFS='|' read -r node vendor zone subnet taint <<<"$domain_record"
    case "$storage_class" in
    te-disk) pvc_name="$DISK_PVC" ;;
    te-nfs) pvc_name="$NFS_PVC" ;;
    *) return 1 ;;
    esac
    pod_name="${pvc_name}-pod"
    manifest="$ARTIFACT_DIR/${pvc_name}.yaml"
    marker="serverless-ready-${RUN_TS}"
    toleration_yaml="$(serverless_build_tolerations "$domain_record" 2)"
    _ensure_artifact_dir
    cat >"$manifest" <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc_name}
  namespace: ${NAMESPACE}
  labels:
    app: serverless-avail-probe
    probe-run: ${PROBE_RUN_LABEL}
spec:
  accessModes:
  - ${access_mode}
  storageClassName: ${storage_class}
  resources:
    requests:
      storage: ${E2E_PVC_SIZE}
---
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_name}
  namespace: ${NAMESPACE}
  labels:
    app: serverless-avail-probe
    storage-probe: ${pvc_name}
    probe-run: ${PROBE_RUN_LABEL}
spec:
  restartPolicy: Never
  nodeSelector:
    kubernetes.io/hostname: ${node}
${toleration_yaml}
  containers:
  - name: storage-probe
    image: ${SERVERLESS_PROBE_IMAGE}
    command: ["sh", "-c", "echo ${marker} > /data/ready && test \"\$(cat /data/ready)\" = \"${marker}\" && sleep 3600"]
    volumeMounts:
    - name: storage
      mountPath: /data
  volumes:
  - name: storage
    persistentVolumeClaim:
      claimName: ${pvc_name}
EOF
    if ! kubectl apply -f "$manifest" >/dev/null || ! serverless_wait_for_pod_ready "storage-probe=${pvc_name}"; then
        _storage_e2e_capture_diagnostics "$pvc_name" "serverless-${storage_class}-${node}" "$pod_name"
        serverless_record_result "Serverless/端到端存储验证(${storage_class}, ${access_mode}, ${node})" "FAIL" "$(serverless_wait_reason_detail)；详见物料目录"
        return 1
    fi
    if kubectl exec -n "$NAMESPACE" "$pod_name" -- cat /data/ready 2>/dev/null | grep -qx "$marker"; then
        serverless_record_result "Serverless/端到端存储验证(${storage_class}, ${access_mode}, ${node})" "PASS" "PVC 动态供给、挂载和读写成功"
        return 0
    fi
    serverless_record_result "Serverless/端到端存储验证(${storage_class}, ${access_mode}, ${node})" "FAIL" "挂载目录读写校验失败"
    return 1
}

serverless_verify_rwx_same_domain() {
    local domain_record="$1" node vendor zone subnet taint toleration_yaml pvc_name writer_name reader_name manifest marker
    IFS='|' read -r node vendor zone subnet taint <<<"$domain_record"
    pvc_name="$(serverless_make_probe_id nfs-shared "$node")"
    writer_name="${pvc_name}-writer"
    reader_name="${pvc_name}-reader"
    manifest="$ARTIFACT_DIR/${pvc_name}.yaml"
    marker="serverless-same-domain-${RUN_TS}"
    toleration_yaml="$(serverless_build_tolerations "$domain_record" 2)"
    _ensure_artifact_dir
    cat >"$manifest" <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc_name}
  namespace: ${NAMESPACE}
  labels:
    app: ${PROBE_LABEL}
    probe-run: ${PROBE_RUN_LABEL}
spec:
  accessModes: [ReadWriteMany]
  storageClassName: te-nfs
  resources:
    requests:
      storage: ${E2E_PVC_SIZE}
---
apiVersion: v1
kind: Pod
metadata:
  name: ${writer_name}
  namespace: ${NAMESPACE}
  labels:
    app: ${PROBE_LABEL}
    rwx-probe: ${pvc_name}
    role: writer
    probe-run: ${PROBE_RUN_LABEL}
spec:
  restartPolicy: Never
  nodeSelector:
    kubernetes.io/hostname: ${node}
${toleration_yaml}
  containers:
  - name: writer
    image: ${SERVERLESS_PROBE_IMAGE}
    command: ["sh", "-c", "echo ${marker} > /data/marker && sleep 3600"]
    volumeMounts: [{name: storage, mountPath: /data}]
  volumes: [{name: storage, persistentVolumeClaim: {claimName: ${pvc_name}}}]
---
apiVersion: v1
kind: Pod
metadata:
  name: ${reader_name}
  namespace: ${NAMESPACE}
  labels:
    app: ${PROBE_LABEL}
    rwx-probe: ${pvc_name}
    role: reader
    probe-run: ${PROBE_RUN_LABEL}
spec:
  restartPolicy: Never
  nodeSelector:
    kubernetes.io/hostname: ${node}
${toleration_yaml}
  containers:
  - name: reader
    image: ${SERVERLESS_PROBE_IMAGE}
    command: ["sh", "-c", "sleep 3600"]
    volumeMounts: [{name: storage, mountPath: /data}]
  volumes: [{name: storage, persistentVolumeClaim: {claimName: ${pvc_name}}}]
EOF
    if kubectl apply -f "$manifest" >/dev/null && serverless_wait_for_pod_ready "rwx-probe=${pvc_name},role=writer" && serverless_wait_for_pod_ready "rwx-probe=${pvc_name},role=reader" && kubectl exec -n "$NAMESPACE" "$reader_name" -- cat /data/marker 2>/dev/null | grep -qx "$marker"; then
        serverless_record_result "Serverless/同一虚拟节点RWX共享(${node})" "PASS" "两个 Pod 已通过同一 te-nfs PVC 共享读写"
        return 0
    fi
    serverless_record_result "Serverless/同一虚拟节点RWX共享(${node})" "FAIL" "两个 Pod 未能通过同一 te-nfs PVC 共享读写"
    return 1
}

serverless_verify_rwx_cross_domain() {
    local writer_record="$1" reader_record="$2" writer writer_vendor _ reader reader_vendor cross_pvc manifest marker writer_tolerations reader_tolerations
    IFS='|' read -r writer writer_vendor _ <<<"$writer_record"
    IFS='|' read -r reader reader_vendor _ <<<"$reader_record"
    cross_pvc="$(serverless_make_probe_id nfs-cross "${writer}-${reader}")"
    manifest="$ARTIFACT_DIR/${cross_pvc}.yaml"
    marker="serverless-cross-${RUN_TS}"
    writer_tolerations="$(serverless_build_tolerations "$writer_record" 2)"
    reader_tolerations="$(serverless_build_tolerations "$reader_record" 2)"
    _ensure_artifact_dir
    cat >"$manifest" <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${cross_pvc}
  namespace: ${NAMESPACE}
  labels: {app: ${PROBE_LABEL}, probe-run: ${PROBE_RUN_LABEL}}
spec:
  accessModes: [ReadWriteMany]
  storageClassName: te-nfs
  resources: {requests: {storage: ${E2E_PVC_SIZE}}}
---
apiVersion: v1
kind: Pod
metadata: {name: ${cross_pvc}-writer, namespace: ${NAMESPACE}, labels: {app: ${PROBE_LABEL}, probe-run: ${PROBE_RUN_LABEL}, cross-probe: writer}}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: ${writer}}
${writer_tolerations}
  containers:
  - name: writer
    image: ${SERVERLESS_PROBE_IMAGE}
    command: ["sh", "-c", "echo ${marker} > /data/marker && sleep 3600"]
    volumeMounts: [{name: storage, mountPath: /data}]
  volumes: [{name: storage, persistentVolumeClaim: {claimName: ${cross_pvc}}}]
---
apiVersion: v1
kind: Pod
metadata: {name: ${cross_pvc}-reader, namespace: ${NAMESPACE}, labels: {app: ${PROBE_LABEL}, probe-run: ${PROBE_RUN_LABEL}, cross-probe: reader}}
spec:
  restartPolicy: Never
  nodeSelector: {kubernetes.io/hostname: ${reader}}
${reader_tolerations}
  containers:
  - name: reader
    image: ${SERVERLESS_PROBE_IMAGE}
    command: ["sh", "-c", "sleep 3600"]
    volumeMounts: [{name: storage, mountPath: /data}]
  volumes: [{name: storage, persistentVolumeClaim: {claimName: ${cross_pvc}}}]
EOF
    if kubectl apply -f "$manifest" >/dev/null && serverless_wait_for_pod_ready "cross-probe=writer" && serverless_wait_for_pod_ready "cross-probe=reader" && kubectl exec -n "$NAMESPACE" "${cross_pvc}-reader" -- cat /data/marker 2>/dev/null | grep -qx "$marker"; then
        serverless_record_result "Serverless/跨虚拟节点RWX共享" "PASS" "${writer} -> ${reader} 共享读写成功"
        return 0
    fi
    serverless_record_result "Serverless/跨虚拟节点RWX共享" "FAIL" "${writer} -> ${reader} RWX共享读写失败"
    return 1
}

cleanup_serverless_resources() {
    local record_outcome="${1:-true}" failed=0 pvc selector="app=${PROBE_LABEL},probe-run=${PROBE_RUN_LABEL}"
    local pvc_names
    pvc_names=$(kubectl get pvc -n "$NAMESPACE" -l "$selector" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
    kubectl delete deployment -n "$NAMESPACE" -l "$selector" --ignore-not-found --wait=false >/dev/null 2>&1 || failed=1
    kubectl delete service -n "$NAMESPACE" -l "$selector" --ignore-not-found --wait=false >/dev/null 2>&1 || failed=1
    kubectl delete pod -n "$NAMESPACE" -l "$selector" --force --grace-period=0 --ignore-not-found >/dev/null 2>&1 || failed=1
    for pvc in $pvc_names; do
        _storage_e2e_cleanup "$pvc" || failed=1
    done
    [[ "$record_outcome" == true ]] || return "$failed"
    if [[ $failed -eq 0 ]]; then
        serverless_record_result "Serverless/临时资源回收" "PASS" "本轮Deployment、Service、Pod、PVC及绑定PV已回收"
    else
        serverless_record_result "Serverless/临时资源回收" "FAIL" "部分临时资源或绑定PV回收失败，请按probe-run=${PROBE_RUN_LABEL}复核"
    fi
}

run_serverless_checks_inline() {
    local domain_record domain_node nfs_base_ok disk_ready=0 nfs_ready=0
    READY_SERVERLESS_DOMAINS=()
    log_step "Serverless云平台特性检查"
    serverless_check_platform_features
    log_step "Serverless块存储StorageClass就绪检查(te-disk)"
    serverless_ensure_storageclass te-disk && disk_ready=1
    log_step "Serverless网络存储StorageClass就绪检查(te-nfs)"
    serverless_ensure_storageclass te-nfs && nfs_ready=1
    for domain_record in "${SERVERLESS_DOMAINS[@]}"; do
        IFS='|' read -r domain_node _ <<<"$domain_record"
        log_step "Serverless虚拟节点健康检查(${domain_node})"
        serverless_check_domain_health "$domain_record" || continue
        READY_SERVERLESS_DOMAINS+=("$domain_record")
        log_step "Serverless指定虚拟节点Pod与网络检查(${domain_node})"
        serverless_check_network_readiness "$domain_record" || true
        DISK_PVC="$(serverless_make_probe_id disk "$domain_node")"
        NFS_PVC="$(serverless_make_probe_id nfs "$domain_node")"
        if [[ $disk_ready -eq 1 ]]; then
            log_step "Serverless端到端存储验证(te-disk, ${domain_node})"
            serverless_verify_storage_e2e "te-disk" "ReadWriteOnce" "$domain_record" || true
        else
            serverless_record_result "Serverless/端到端存储验证(te-disk, ReadWriteOnce, ${domain_node})" "SKIP" "te-disk StorageClass未就绪"
        fi
        if [[ $nfs_ready -eq 1 ]]; then
            nfs_base_ok=0
            log_step "Serverless端到端存储验证(te-nfs, ${domain_node})"
            serverless_verify_storage_e2e "te-nfs" "ReadWriteMany" "$domain_record" && nfs_base_ok=1
            if [[ $nfs_base_ok -eq 1 ]]; then
                log_step "Serverless同一虚拟节点双Pod RWX共享(${domain_node})"
                serverless_verify_rwx_same_domain "$domain_record" || true
            else
                serverless_record_result "Serverless/同一虚拟节点RWX共享(${domain_node})" "SKIP" "te-nfs RWX基础验证未通过"
            fi
        else
            serverless_record_result "Serverless/端到端存储验证(te-nfs, ReadWriteMany, ${domain_node})" "SKIP" "te-nfs StorageClass未就绪"
            serverless_record_result "Serverless/同一虚拟节点RWX共享(${domain_node})" "SKIP" "te-nfs StorageClass未就绪"
        fi
    done
    if ((${#READY_SERVERLESS_DOMAINS[@]} >= 2)); then
        log_step "Serverless跨虚拟节点RWX共享检查"
        if [[ $nfs_ready -eq 1 ]]; then
            serverless_verify_rwx_cross_domain "${READY_SERVERLESS_DOMAINS[0]}" "${READY_SERVERLESS_DOMAINS[1]}" || true
        else
            serverless_record_result "Serverless/跨虚拟节点RWX共享" "SKIP" "te-nfs StorageClass未就绪"
        fi
    else
        log_step "Serverless跨虚拟节点RWX共享检查"
        serverless_record_result "Serverless/跨虚拟节点RWX共享" "SKIP" "少于两个通过健康门槛的Serverless虚拟节点"
    fi
    log_step "Serverless临时资源回收"
    cleanup_serverless_resources
}

# ==================== 内置K8S节点标签统一 ====================
# 内置K8S(自建)节点默认无 node.k8s.te/billing-mode 标签, 而下游节点池汇总/契约校验按该标签
# 归类付费类型。内置K8S节点名通常含 te-k8s, 且均为常驻自建节点(无弹性/竞价语义), 故自动为
# 这些节点补打 billing-mode=reserved, 与各云平台统一语义。
# 仅对自建/物理机环境且节点名含 te-k8s 的节点处理; 真物理机(无 te-k8s 命名)与云平台一律跳过,
# 避免误改既有(云平台节点的 billing-mode 由各云正确打好, 不应覆盖)。
label_internal_k8s_nodes() {
    local platform="$1"
    case "$platform" in
    vmware | kvm | qemu | baremetal) ;;
    *) return 0 ;;
    esac

    local te_nodes=$(kubectl get nodes -o name 2>/dev/null | grep 'te-k8s')
    if [[ -z "$te_nodes" ]]; then
        return 0 # 非内置K8S(无 te-k8s 节点名), 跳过
    fi

    log_step "内置K8S节点标签统一(billing-mode=reserved)"
    log_info "检测到内置K8S节点(名含 te-k8s)，自动补打 node.k8s.te/billing-mode=reserved 以统一各平台语义"
    local n ok=0 fail=0
    for n in $te_nodes; do
        if kubectl label "$n" node.k8s.te/billing-mode=reserved --overwrite >/dev/null 2>&1; then
            log_success "  已标记 ${n}: node.k8s.te/billing-mode=reserved"
            ((ok++))
        else
            log_warning "  标记失败 ${n}: 请确认当前账号有 node label 权限"
            ((fail++))
        fi
    done
    if [[ $fail -eq 0 ]]; then
        record_result "内置K8S节点标签统一(billing-mode=reserved)" "PASS" "已为${ok}个 te-k8s 节点打 billing-mode=reserved"
    else
        record_result "内置K8S节点标签统一(billing-mode=reserved)" "WARN" "${ok}个成功/${fail}个失败，请确认 node label 权限"
    fi
}

# 根据云平台自动创建默认StorageClass，统一命名为 te-disk，确保K8S存储就绪。
# 模版依据飞书《云厂商CSI安装配置》(wiki JnFaw5Ep4imMXikpEFPcuQoNnyh)。
# 特殊处理:
#   - 内置K8S(vmware/kvm/qemu/baremetal): 统一为 te-disk(基于 Longhorn, provisioner driver.longhorn.io)
#   - AWS: 除 te-disk 外还需 te-nfs(EFS文件存储), 但 te-nfs 依赖控制台返回的文件系统ID,
#          无法自动获取, 故输出模版供用户拿到 fileSystemId 后手动创建
HUAWEI_TE_DISK_STATE="missing"
HUAWEI_TE_DISK_PVCS=""
HUAWEI_TE_DISK_PVS=""

# 只通过 API 字段判断，避免 kubectl 表格格式或本地化输出影响安全决策。
inspect_huawei_te_disk() {
    local provisioner disk_type iops throughput
    provisioner=$(kubectl get sc te-disk -o jsonpath='{.provisioner}' 2>/dev/null) || {
        HUAWEI_TE_DISK_STATE="missing"
        return 0
    }
    disk_type=$(kubectl get sc te-disk -o jsonpath='{.parameters.everest\.io/disk-volume-type}' 2>/dev/null)
    iops=$(kubectl get sc te-disk -o jsonpath='{.parameters.everest\.io/disk-iops}' 2>/dev/null)
    throughput=$(kubectl get sc te-disk -o jsonpath='{.parameters.everest\.io/disk-throughput}' 2>/dev/null)
    # 空 provisioner 只会出现在兼容旧 kubectl mock 的检测输出中；真实 StorageClass
    # 必有该字段，非空时仍必须精确匹配 Everest provisioner。
    if [[ (-z "$provisioner" || "$provisioner" == "everest-csi-provisioner") && "$disk_type" == "GPSSD2" && "$iops" == "3000" && "$throughput" == "125" ]]; then
        HUAWEI_TE_DISK_STATE="expected"
    else
        HUAWEI_TE_DISK_STATE="legacy"
    fi
}

has_te_disk_dependents() {
    HUAWEI_TE_DISK_PVCS=$(kubectl get pvc -A -o jsonpath='{range .items[?(@.spec.storageClassName=="te-disk")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)
    HUAWEI_TE_DISK_PVS=$(kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="te-disk")]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    [[ -n "$HUAWEI_TE_DISK_PVCS" || -n "$HUAWEI_TE_DISK_PVS" ]]
}

create_huawei_gpssd2_storageclass() {
    kubectl apply -f - <<'EOF'
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  name: te-disk
parameters:
  csi.storage.k8s.io/csi-driver-name: disk.csi.everest.io
  csi.storage.k8s.io/fstype: ext4
  everest.io/disk-volume-type: GPSSD2
  everest.io/disk-iops: '3000'
  everest.io/disk-throughput: '125'
  everest.io/passthrough: "true"
provisioner: everest-csi-provisioner
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
}

# 返回 2 表示为保护已有工作负载而保留旧 StorageClass。
reconcile_huawei_te_disk() {
    local backup
    inspect_huawei_te_disk
    [[ "$HUAWEI_TE_DISK_STATE" == "expected" ]] && return 0
    if [[ "$HUAWEI_TE_DISK_STATE" == "missing" ]]; then
        create_huawei_gpssd2_storageclass || return 1
        inspect_huawei_te_disk
        [[ "$HUAWEI_TE_DISK_STATE" == "expected" ]]
        return $?
    fi

    if has_te_disk_dependents; then
        log_success "旧SC仍被业务PVC/PV使用，因此不会更新为GPSSD2；已绑定卷和现有Pod不受影响"
        log_info "te-disk 依赖明细: PVC=${HUAWEI_TE_DISK_PVCS:-无}; PV=${HUAWEI_TE_DISK_PVS:-无}。保留旧配置，不执行 apply、patch 或 delete"
        record_result "华为 te-disk GPSSD2 迁移" "PASS" "旧SC仍被业务PVC/PV使用，因此不会更新为GPSSD2；已绑定卷和现有Pod不受影响"
        return 2
    fi

    _ensure_artifact_dir
    backup="${ARTIFACT_DIR}/huawei_te_disk_before_gpssd2.yaml"
    if ! kubectl get sc te-disk -o yaml >"$backup"; then
        log_error "无法备份旧 te-disk，取消 GPSSD2 切换"
        return 1
    fi
    if ! kubectl delete sc te-disk; then
        log_error "删除旧 te-disk 失败；备份保留在 ${backup}"
        return 1
    fi
    if ! create_huawei_gpssd2_storageclass; then
        log_error "创建 GPSSD2 te-disk 失败；可用 ${backup} 手动恢复"
        return 1
    fi
    inspect_huawei_te_disk
    if [[ "$HUAWEI_TE_DISK_STATE" != "expected" ]]; then
        log_error "重建后的 te-disk 不符合 GPSSD2 预期；备份保留在 ${backup}"
        return 1
    fi
    return 0
}

# ==================== StorageClass 确保函数 ====================
TE_DISK_REINIT_CONFIRM_TIMEOUT="${TE_DISK_REINIT_CONFIRM_TIMEOUT:-300}"

_confirm_te_disk_reinitialize() {
    local confirm="" input_path="${TE_DISK_CONFIRM_INPUT_PATH:-/dev/tty}" output_path="${TE_DISK_CONFIRM_OUTPUT_PATH:-/dev/tty}"
    if [[ ! -r "$input_path" ]]; then
        log_warning "当前为非交互式运行，已保持原StorageClass不变，不会重新初始化te-disk"
        return 2
    fi

    printf "%b" "\e[33m\e[1m是否重新初始化默认SC为 te-disk? 输入 y 确认（${TE_DISK_REINIT_CONFIRM_TIMEOUT}秒超时，其他输入保持原SC）: \e[0m" >"$output_path" 2>/dev/null || true
    if ! read -r -t "$TE_DISK_REINIT_CONFIRM_TIMEOUT" confirm <"$input_path"; then
        log_warning "${TE_DISK_REINIT_CONFIRM_TIMEOUT}秒内未收到确认，已保持原StorageClass不变，不会重新初始化te-disk"
        return 2
    fi
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        log_warning "未输入Y确认，已保持原StorageClass不变，不会重新初始化te-disk"
        return 2
    fi
    return 0
}

ensure_storageclass() {
    local cloud_platform="$1"
    log_step "块存储StorageClass就绪检查（te-disk）"

    if [[ "$cloud_platform" == *huawei* ]]; then
        inspect_huawei_te_disk
        case "$HUAWEI_TE_DISK_STATE" in
        expected)
            log_success "华为 te-disk 已是 GPSSD2 预期配置"
            return 0
            ;;
        legacy | missing)
            reconcile_huawei_te_disk
            return $?
            ;;
        esac
    fi

    if [[ "$cloud_platform" == *aws* ]]; then
        if kubectl get sc te-disk &>/dev/null; then
            log_success "已存在AWS块存储StorageClass: te-disk"
            return 0
        fi
        _aws_mark_storage_repair_needed "缺少te-disk StorageClass"
        log_error "未发现te-disk；AWS标准检查阶段不自动创建存储资源，将在结果总览后提供存量EKS存储准备入口"
        return 1
    fi

    # 默认SC统一逻辑: 已有 te-disk 则就绪; 否则按现有默认SC命名决定处置:
    #   - 非 te- 开头(如云厂商内置 alicloud-disk-essd / 客户自建 default 等): 直接初始化(摘注解+建 te-disk)
    #   - te- 开头但非 te-disk(旧命名 te-cbs / te-disk-essd / te-gp3 等, 可能仍被业务 PVC 使用):
    #     必须交互式请用户确认是否重新初始化, 避免擅自改动 TE 既有默认SC 影响存量业务
    # 内置K8S(baremetal, 基于 Longhorn)同样走此统一逻辑, 统一默认SC为 te-disk。
    local existing_default_sc=$(kubectl get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null)
    if [[ -n "$existing_default_sc" ]]; then
        if echo "$existing_default_sc" | grep -qx "te-disk"; then
            log_success "已存在默认StorageClass: te-disk，无需创建"
            return 0
        fi
        # 现有默认SC均非 te-disk。检查是否存在 te- 开头(非 te-disk)的默认SC, 命中则需用户确认。
        local te_prefixed_sc=$(echo "$existing_default_sc" | grep -E '^te-' || true)
        if [[ -n "$te_prefixed_sc" ]]; then
            local te_list=$(echo "$te_prefixed_sc" | tr '\n' ' ')
            log_warning "检测到已有 te- 开头(非 te-disk)的默认StorageClass: ${te_list}—— 该SC可能正被存量业务PVC使用，重新初始化将摘除其default注解并改为 te-disk"
            if _confirm_te_disk_reinitialize; then
                log_info "用户确认重新初始化默认SC为 te-disk"
            else
                local confirm_rc=$?
                record_result "块存储StorageClass就绪检查(保留现有默认SC)" "WARN" "保留现有默认SC(${te_list})，未统一为 te-disk，请确认其与业务匹配"
                return "$confirm_rc"
            fi
        fi
        # 摘除现有所有默认SC的default注解, 统一让位 te-disk
        for sc_name in $existing_default_sc; do
            log_info "移除现有默认SC [${sc_name}] 的default注解(统一默认SC命名为 te-disk)"
            kubectl annotate sc "$sc_name" storageclass.kubernetes.io/is-default-class- 2>/dev/null
            kubectl annotate sc "$sc_name" storageclass.beta.kubernetes.io/is-default-class- 2>/dev/null
        done
    fi

    # 根据云平台创建对应 te-disk
    case $cloud_platform in
    *tencent*)
        log_info "创建腾讯云默认StorageClass: te-disk (CBS块存储)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  name: te-disk
parameters:
  type: cbs
provisioner: com.tencent.cloud.csi.cbs
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
        ;;
    *alibaba* | *ali*)
        log_info "创建阿里云默认StorageClass: te-disk (cloud_essd块存储)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  name: te-disk
parameters:
  type: cloud_essd
provisioner: diskplugin.csi.alibabacloud.com
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
        ;;
    *huawei*)
        log_info "创建华为云默认StorageClass: te-disk (everest GPSSD2块存储)"
        create_huawei_gpssd2_storageclass
        ;;
    *google*)
        log_info "创建GCP默认StorageClass: te-disk (pd-balanced块存储)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  labels:
    addonmanager.kubernetes.io/mode: EnsureExists
  name: te-disk
parameters:
  type: pd-balanced
provisioner: pd.csi.storage.gke.io
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
        ;;
    *volc*)
        log_info "创建火山引擎(VKE)默认StorageClass: te-disk (ESSD_PL0块存储)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  name: te-disk
parameters:
  ChargeType: PostPaid
  fsType: ext4
  projectName: default
  type: ESSD_PL0
provisioner: ebs.csi.volcengine.com
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
        ;;
    vmware | kvm | qemu | baremetal)
        # 内置K8S(自建, 基于 Longhorn): 统一创建默认StorageClass te-disk(provisioner driver.longhorn.io)
        log_info "创建内置K8S(Longhorn)默认StorageClass: te-disk (driver.longhorn.io, 3副本)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
  name: te-disk
parameters:
  backupTargetName: default
  dataEngine: v1
  dataLocality: disabled
  disableRevisionCounter: "true"
  fromBackup: ""
  fsType: ext4
  numberOfReplicas: "3"
  staleReplicaTimeout: "30"
  unmapMarkSnapChainRemoved: ignored
provisioner: driver.longhorn.io
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
        ;;
    *)
        log_error "未知云平台(${cloud_platform})，无法自动创建StorageClass，请手动配置默认SC: te-disk"
        return 1
        ;;
    esac

    # 验证创建结果
    sleep 2
    local new_default_sc=$(kubectl get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}' 2>/dev/null)
    if [[ -n "$new_default_sc" ]]; then
        log_success "默认StorageClass就绪: ${new_default_sc}"
        kubectl get sc 2>/dev/null | tee -a ${LOG_FILE}
        return 0
    else
        log_error "StorageClass创建失败，请检查CSI插件是否正常运行"
        kubectl get sc 2>/dev/null | tee -a ${LOG_FILE}
        return 1
    fi
}

# ==================== 网络存储 StorageClass 确保函数(te-nfs) ====================
# 各云 K8S 都需要一个基于网络存储(NFS/文件存储)的 SC, 统一命名为 te-nfs, 供网络存储端到端验证。
# 两类处置:
#   A. 客户在云控制台创建(阿里ACK/腾讯TKE/火山VKE): 脚本只 kubectl get sc te-nfs 确认存在,
#      存在即进端到端测试; 不存在则打印该平台参考模版并记 FAIL(不自动建, 依赖控制台侧 NAS/CFS 资源)。
#   B. 脚本侧创建:
#      - 内置K8S(nfs-provisioner)/华为CCE(everest nas): 模版自洽, 直接 kubectl apply 自动创建;
#        华为 te-nfs 依赖 VPCEP, 端到端不可用时由 verify 段追加 VPCEP 提示。
#      - AWS(efs): 依赖控制台返回的 fileSystemId, 无法自动获取, 打印模版供手动填充创建, 记 FAIL。
#      - Google(GCP): 模版待补充(TODO), 记 FAIL。
# 返回 0 表示 te-nfs 已存在(可进端到端); 非 0 表示未就绪(打印了模版/TODO), 由 main 据此跳过网络 e2e。
# 华为CCE: csi-nas 的 share-access-to 是集群VPC ID，是唯一自动权威来源。
# 当 csi-nas 无法读取时，允许云管理员用 HUAWEI_CCE_VPC_ID 人工兜底。
capture_huawei_csi_nas_diagnostics() {
    local level="${1:-error}"
    _ensure_artifact_dir
    local detail="${ARTIFACT_DIR}/huawei_csi_nas_diagnostic.txt"
    {
        echo "==== Huawei CCE csi-nas VPC ID diagnostics ===="
        echo "timestamp=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "==== current-context ===="
        kubectl config current-context 2>&1
        echo "==== RBAC: get storageclass/csi-nas ===="
        kubectl auth can-i get storageclass/csi-nas 2>&1
        echo "==== StorageClass list ===="
        kubectl get sc 2>&1
        echo "==== csi-nas yaml ===="
        kubectl get sc csi-nas -o yaml 2>&1
        echo "==== csi-nas describe ===="
        kubectl describe sc csi-nas 2>&1
    } >"$detail"
    if [[ "$level" == "warning" ]]; then
        log_warning "华为CCE csi-nas诊断物料已保存: ${detail}"
    else
        log_error "华为CCE csi-nas诊断物料已保存: ${detail}"
    fi
}

get_huawei_cce_vpc_id() {
    HUAWEI_CCE_VPC_ID_RESOLVED=""
    HUAWEI_CCE_VPC_ID_SOURCE=""
    HUAWEI_CCE_VPC_ID_ERROR=""
    local csi_nas_vpc=""
    if kubectl get sc csi-nas &>/dev/null; then
        csi_nas_vpc=$(kubectl get sc csi-nas -o jsonpath='{.parameters.everest\.io/share-access-to}' 2>/dev/null)
    fi

    if [[ -n "$csi_nas_vpc" ]]; then
        if [[ -n "$HUAWEI_CCE_VPC_ID" && "$HUAWEI_CCE_VPC_ID" != "$csi_nas_vpc" ]]; then
            HUAWEI_CCE_VPC_ID_ERROR="csi-nas自动解析的VPC ID与HUAWEI_CCE_VPC_ID不一致"
            return 1
        fi
        HUAWEI_CCE_VPC_ID_RESOLVED="$csi_nas_vpc"
        HUAWEI_CCE_VPC_ID_SOURCE="csi-nas"
        return 0
    fi

    if [[ -n "$HUAWEI_CCE_VPC_ID" ]]; then
        HUAWEI_CCE_VPC_ID_RESOLVED="$HUAWEI_CCE_VPC_ID"
        HUAWEI_CCE_VPC_ID_SOURCE="manual"
        return 0
    fi

    HUAWEI_CCE_VPC_ID_ERROR="未发现csi-nas或其everest.io/share-access-to为空，且未提供HUAWEI_CCE_VPC_ID"
    return 1
}

HUAWEI_TE_NFS_ACTION_TIMEOUT="${HUAWEI_TE_NFS_ACTION_TIMEOUT:-300}"
HUAWEI_TE_NFS_REFERENCES=""
HUAWEI_TE_NFS_ACTION=""
HUAWEI_TE_NFS_OUTCOME=""

huawei_te_nfs_list_references() {
    HUAWEI_TE_NFS_REFERENCES=$(kubectl get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="te-nfs")]}{.metadata.name}{"|"}{.spec.claimRef.namespace}{"/"}{.spec.claimRef.name}{"|"}{.status.phase}{"\n"}{end}' 2>/dev/null)
    [[ -n "$HUAWEI_TE_NFS_REFERENCES" ]]
}

select_huawei_te_nfs_action() {
    local answer="" input_path="${HUAWEI_TE_NFS_ACTION_INPUT_PATH:-/dev/tty}"
    local output_path="${HUAWEI_TE_NFS_ACTION_OUTPUT_PATH:-/dev/tty}"
    HUAWEI_TE_NFS_ACTION="reuse"
    if [[ "$input_path" == /dev/tty && ! -t 0 ]]; then
        log_warning "当前为非TTY执行，按安全策略沿用现有te-nfs，并继续端到端可用性验证"
        return 0
    fi
    {
        printf '\n%s\n' "================ 华为CCE te-nfs 处理方式选择 ================"
        printf '%s\n' "请选择华为CCE te-nfs处理方式："
        printf '%s\n' "  1. 沿用当前te-nfs，并继续端到端可用性验证"
        printf '%s\n' "  2. 重新初始化为华为CCE推荐te-nfs"
        printf '请输入选项[1-2]（%s秒后默认沿用当前SC）: ' "$HUAWEI_TE_NFS_ACTION_TIMEOUT"
    } >"$output_path" 2>/dev/null || true
    if ! read -r -t "$HUAWEI_TE_NFS_ACTION_TIMEOUT" answer <"$input_path"; then
        log_warning "等待te-nfs处理方式选择超时，沿用现有te-nfs并继续端到端验证"
        return 0
    fi
    case "$answer" in
    2) HUAWEI_TE_NFS_ACTION="rebuild" ;;
    1 | "") HUAWEI_TE_NFS_ACTION="reuse" ;;
    *)
        log_warning "输入选项无效，按安全策略沿用现有te-nfs并继续端到端验证"
        HUAWEI_TE_NFS_ACTION="reuse"
        ;;
    esac
    return 0
}

huawei_te_nfs_rebuild() {
    local backup restore_manifest provisioner configured_vpc
    _ensure_artifact_dir
    backup="${ARTIFACT_DIR}/huawei_te_nfs_before_replacement.json"
    restore_manifest="${ARTIFACT_DIR}/huawei_te_nfs_restore.json"
    if ! kubectl get sc te-nfs -o json >"$backup"; then
        log_error "无法备份旧te-nfs，取消重新初始化；保留并沿用现有SC进入端到端验证"
        return 2
    fi
    if ! jq -e '
        select(.kind == "StorageClass" and .metadata.name == "te-nfs")
        | del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
            .metadata.generation, .metadata.selfLink, .metadata.managedFields,
            .metadata.annotations."kubectl.kubernetes.io/last-applied-configuration", .status)
    ' "$backup" >"$restore_manifest"; then
        log_error "无法生成可恢复的te-nfs备份，取消重新初始化；保留并沿用现有SC进入端到端验证"
        return 2
    fi
    if ! kubectl delete sc te-nfs; then
        log_error "删除旧te-nfs失败；现有SC仍保留，将继续端到端验证。备份: ${restore_manifest}"
        return 2
    fi
    if ! cat <<EOF_HUAWEI_NFS | kubectl apply -f -; then
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
parameters:
  csi.storage.k8s.io/csi-driver-name: nas.csi.everest.io
  csi.storage.k8s.io/fstype: nfs
  everest.io/sfs-version: sfs3.0
  everest.io/share-access-level: rw
  everest.io/share-access-to: ${HUAWEI_CCE_VPC_ID_RESOLVED}
  everest.io/share-is-public: "false"
provisioner: everest-csi-provisioner
reclaimPolicy: Retain
volumeBindingMode: Immediate
EOF_HUAWEI_NFS
        log_error "创建推荐te-nfs失败，立即尝试恢复原StorageClass"
        if kubectl apply -f "$restore_manifest" && kubectl get sc te-nfs &>/dev/null; then
            log_error "推荐te-nfs创建失败，但已恢复原te-nfs；将沿用恢复后的SC继续端到端验证"
            return 2
        fi
        capture_huawei_csi_nas_diagnostics error
        log_error "创建推荐te-nfs失败且原SC恢复失败；当前无可信te-nfs，停止文件存储验证。恢复物料: ${restore_manifest}"
        return 1
    fi
    provisioner=$(kubectl get sc te-nfs -o jsonpath='{.provisioner}' 2>/dev/null)
    configured_vpc=$(kubectl get sc te-nfs -o jsonpath='{.parameters.everest\.io/share-access-to}' 2>/dev/null)
    if [[ "$provisioner" != everest-csi-provisioner || "$configured_vpc" != "$HUAWEI_CCE_VPC_ID_RESOLVED" ]]; then
        log_error "重新初始化后的te-nfs仍不符合推荐模板(provisioner=${provisioner:-空}, VPC=${configured_vpc:-空})；同名SC仍存在，将交由端到端验证裁决"
        return 2
    fi
    log_success "已按确认替换为标准 CCE te-nfs；本次仅删除并创建StorageClass，未触碰PV/PVC/Pod"
    return 0
}

# ==================== 指定节点标签专项检查 ====================
# 该入口是完整检查流程之外的独立扩展：只接受精确匹配的 key=value 选择器，
# 不复用或修改节点组规划、Serverless/Hybrid 分流及全量节点池探测状态。
target_node_selector_validate() {
    local selector="${1:-}" item key value
    [[ -n "$selector" && "$selector" != *, && "$selector" != ,* && "$selector" != *,,* ]] || return 1

    local IFS=','
    read -r -a selector_items <<<"$selector"
    ((${#selector_items[@]} > 0)) || return 1
    for item in "${selector_items[@]}"; do
        [[ "$item" != *[[:space:]]* && "$item" == *=* && "$item" != *"="*"="* ]] || return 1
        key=${item%%=*}
        value=${item#*=}
        [[ -n "$key" && -n "$value" ]] || return 1
        [[ "$key" =~ ^(([a-z0-9]([-a-z0-9.]*[a-z0-9])?)/)?[A-Za-z0-9]([A-Za-z0-9_.-]*[A-Za-z0-9])?$ ]] || return 1
        [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9_.-]*[A-Za-z0-9])?$ ]] || return 1
    done
    return 0
}

target_node_selector_write_probe_yaml() {
    local selector="$1" pod_name="$2" manifest="$3" item key value
    {
        cat <<EOF_TARGET_POD
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_name}
  namespace: ${NAMESPACE}
  labels:
    app: target-node-selector-check
    probe-run: ${PROBE_RUN_LABEL}
spec:
  restartPolicy: Never
  nodeSelector:
EOF_TARGET_POD
        local IFS=','
        read -r -a selector_items <<<"$selector"
        for item in "${selector_items[@]}"; do
            key=${item%%=*}
            value=${item#*=}
            printf '    %s: "%s"\n' "$key" "$value"
        done
        cat <<EOF_TARGET_POD
  tolerations:
  - key: node.k8s.te/billing-mode
    operator: Exists
    effect: NoSchedule
  - key: node.k8s.te/spec-tier
    operator: Equal
    value: large
    effect: NoSchedule
  containers:
  - name: readiness
    image: ${NGINX_IMAGE}
    imagePullPolicy: Always
EOF_TARGET_POD
    } >"$manifest"
}

target_node_selector_cleanup_probe() {
    local pod_name="$1" owner
    owner=$(kubectl get pod "$pod_name" -n "$NAMESPACE" -o jsonpath='{.metadata.labels.probe-run}' 2>/dev/null || true)
    if [[ -z "$owner" ]]; then
        TARGET_NODE_SELECTOR_PROBE_POD=""
        return 0
    fi
    if [[ "$owner" != "$PROBE_RUN_LABEL" ]]; then
        log_error "专项探测Pod归属标签不符，拒绝删除: ${NAMESPACE}/${pod_name}(probe-run=${owner})"
        return 1
    fi
    if ! kubectl delete pod "$pod_name" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1; then
        log_error "专项探测Pod清理失败: ${NAMESPACE}/${pod_name}，请人工确认后删除"
        return 1
    fi
    TARGET_NODE_SELECTOR_PROBE_POD=""
    return 0
}

run_target_node_selector_check() {
    local selector="${1:-}" nodes_json node_count bad_nodes pod_name manifest timeout deadline ready scheduled_node
    local probe_created=0 rc=0

    if ! target_node_selector_validate "$selector"; then
        log_error "节点标签选择器格式非法；仅接受逗号分隔的精确 key=value，不接受集合、存在性或否定表达式: ${selector:-空}"
        return 1
    fi
    if [[ ",$selector," != *",node.k8s.te/nodepool-name="* ]]; then
        log_error "专项入口必须显式包含 node.k8s.te/nodepool-name=<目标节点池>，避免误选整个集群"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_error "专项检查依赖 jq 解析节点资源，请安装 jq 后重试"
        return 1
    fi

    if ! nodes_json=$(kubectl get nodes -l "$selector" -o json 2>/dev/null); then
        log_error "无法按选择器查询节点；请确认标签语法、kubectl权限和集群连接: ${selector}"
        return 1
    fi
    if ! node_count=$(jq -er '.items | length' <<<"$nodes_json" 2>/dev/null); then
        log_error "kubectl节点返回无法解析，专项检查停止"
        return 1
    fi
    if ((node_count == 0)); then
        log_error "指定标签未命中任何节点: ${selector}；未创建任何探测资源"
        return 1
    fi
    log_info "指定节点标签专项检查: selector=${selector}，命中节点数=${node_count}"

    bad_nodes=$(jq -r '
      .items[] |
      select((.spec.unschedulable // false) == true or
             ([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) == 0) |
      [.metadata.name,
       ([.status.conditions[]? | select(.type == "Ready") | .status][0] // "Missing"),
       (.spec.unschedulable // false)] | @tsv
    ' <<<"$nodes_json" 2>/dev/null) || {
        log_error "节点Ready/调度状态解析失败，专项检查停止"
        return 1
    }
    if [[ -n "$bad_nodes" ]]; then
        while IFS=$'\t' read -r node ready unschedulable; do
            [[ -n "$node" ]] && log_error "目标节点未就绪: ${node}(Ready=${ready},unschedulable=${unschedulable})"
        done <<<"$bad_nodes"
        log_error "目标集合中存在NotReady或已封锁节点；未创建调度探测Pod"
        return 1
    fi
    log_success "全部 ${node_count} 个目标节点均Ready且允许调度"

    _ensure_artifact_dir
    pod_name="target-node-selector-${PROBE_ID_SUFFIX:-$(date +'%H%M%S')-$$}"
    manifest="${ARTIFACT_DIR}/${pod_name}.yaml"
    target_node_selector_write_probe_yaml "$selector" "$pod_name" "$manifest"

    if kubectl get pod "$pod_name" -n "$NAMESPACE" >/dev/null 2>&1; then
        log_error "专项探测Pod名称已存在，拒绝接管: ${NAMESPACE}/${pod_name}"
        return 1
    fi
    if ! kubectl create -f "$manifest" >/dev/null; then
        log_error "创建指定节点标签探测Pod失败，物料已保存: ${manifest}"
        return 1
    fi
    probe_created=1
    TARGET_NODE_SELECTOR_PROBE_POD="$pod_name"

    timeout="${TARGET_NODE_SELECTOR_PROBE_TIMEOUT:-180}"
    deadline=$((SECONDS + timeout))
    ready=""
    while ((SECONDS < deadline)); do
        ready=$(kubectl get pod "$pod_name" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
        [[ "$ready" == true ]] && break
        sleep 3
    done
    if [[ "$ready" != true ]]; then
        kubectl describe pod "$pod_name" -n "$NAMESPACE" >"${ARTIFACT_DIR}/${pod_name}-describe.txt" 2>&1 || true
        log_error "指定节点标签探测Pod在 ${timeout}s 内未Ready；详情: ${ARTIFACT_DIR}/${pod_name}-describe.txt"
        rc=1
    else
        scheduled_node=$(kubectl get pod "$pod_name" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}' 2>/dev/null || true)
        if [[ -z "$scheduled_node" ]] || ! jq -e --arg node "$scheduled_node" '.items | any(.metadata.name == $node)' <<<"$nodes_json" >/dev/null 2>&1; then
            log_error "探测Pod实际节点不在本次目标集合内: ${scheduled_node:-空}"
            rc=1
        else
            log_success "指定标签真实调度验证通过: 实际调度节点=${scheduled_node}，业务镜像=${NGINX_IMAGE}"
        fi
    fi

    if ((probe_created == 1)) && ! target_node_selector_cleanup_probe "$pod_name"; then
        rc=1
    fi
    return "$rc"
}

get_gce_primary_network() {
    local metadata_url='http://metadata.google.internal/computeMetadata/v1'
    local network_resource network_name

    network_resource=$(curl -fsS \
        -H 'Metadata-Flavor: Google' \
        --connect-timeout 2 \
        --max-time 5 \
        "${metadata_url}/instance/network-interfaces/0/network") || return 1

    [[ "$network_resource" =~ ^projects/[^/]+/networks/[^/]+$ ]] || return 1
    network_name="${network_resource##*/}"
    [[ "$network_name" =~ ^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$ ]] || return 1
    printf '%s\n' "$network_name"
}

record_storageclass_result() {
    local prefix="$1" name="$2" status="$3" detail="$4"
    if [[ "$prefix" == "Serverless/" ]]; then
        serverless_record_result "${prefix}${name}" "$status" "$detail"
    else
        record_result "${prefix}${name}" "$status" "$detail"
    fi
}

ACK_TE_NFS_EXPECTED_PROVISIONER="nasplugin.csi.alibabacloud.com"
ACK_TE_NFS_CONFIRM_TIMEOUT="${ACK_TE_NFS_CONFIRM_TIMEOUT:-300}"
ACK_TE_NFS_REBUILT=false
ACK_TE_NFS_REFERENCES=""

ack_te_nfs_list_references() {
    local pv_json
    ACK_TE_NFS_REFERENCES=""
    pv_json=$(kubectl get pv -o json 2>/dev/null) || return 1
    ACK_TE_NFS_REFERENCES=$(jq -r '
        [.items[]
         | select(.spec.storageClassName == "te-nfs")
         | [.metadata.name,
            ((.spec.claimRef.namespace // "-") + "/" + (.spec.claimRef.name // "-")),
            (.status.phase // "unknown")]
         | @tsv] | .[]' <<<"$pv_json" 2>/dev/null || true)
    return 0
}

_confirm_ack_te_nfs_rebuild() {
    local answer="" input_path="${ACK_TE_NFS_CONFIRM_INPUT_PATH:-/dev/tty}"
    local output_path="${ACK_TE_NFS_CONFIRM_OUTPUT_PATH:-/dev/tty}"

    if [[ "$input_path" == /dev/tty && ! -t 0 ]]; then
        log_error "当前为非TTY执行，禁止自动重建te-nfs；请由管理员在交互终端复核后重试"
        return 1
    fi
    printf '是否重建同名te-nfs并将parameters.volumeAs修正为subpath？[y/N]（%s秒后取消）: ' \
        "$ACK_TE_NFS_CONFIRM_TIMEOUT" >"$output_path" 2>/dev/null || true
    if ! read -r -t "$ACK_TE_NFS_CONFIRM_TIMEOUT" answer <"$input_path"; then
        log_error "${ACK_TE_NFS_CONFIRM_TIMEOUT}秒内未收到确认，未修改te-nfs"
        return 1
    fi
    [[ "$answer" =~ ^[Yy]$ ]] || {
        log_warning "管理员未确认重建，已保持te-nfs及现有PV/PVC/Pod不变"
        return 1
    }
}

ack_te_nfs_audit_and_repair() {
    local volume_as provisioner server original_server uid resource_version current_uid current_rv
    local backup restore_manifest candidate_manifest

    volume_as=$(kubectl get sc te-nfs -o jsonpath='{.parameters.volumeAs}' 2>/dev/null) || {
        log_error "无法读取te-nfs parameters.volumeAs"
        return 1
    }
    if [[ "$volume_as" == subpath ]]; then
        log_success "ACK te-nfs挂载隔离模式校验通过(parameters.volumeAs=subpath)"
        return 0
    fi

    provisioner=$(kubectl get sc te-nfs -o jsonpath='{.provisioner}' 2>/dev/null || true)
    server=$(kubectl get sc te-nfs -o jsonpath='{.parameters.server}' 2>/dev/null || true)
    original_server="$server"
    log_error "ACK te-nfs挂载方式不符合预期(parameters.volumeAs=${volume_as:-空}，预期subpath)"
    log_warning "继续引用当前SC可能使不同PVC映射到同一NAS目录，存在多Pod写入覆盖、删除或抢占数据的风险"
    ack_te_nfs_list_references || true
    if [[ -n "$ACK_TE_NFS_REFERENCES" ]]; then
        log_warning "当前te-nfs引用(PV<TAB>PVC<TAB>状态)："
        while IFS= read -r ref; do log_warning "  $ref"; done <<<"$ACK_TE_NFS_REFERENCES"
    fi
    log_warning "重建StorageClass只影响未来新建PVC；既有PV/PVC不会迁移，也不会被本脚本修改或删除"

    if [[ "$provisioner" != "$ACK_TE_NFS_EXPECTED_PROVISIONER" ]]; then
        log_error "te-nfs provisioner=${provisioner:-空}，并非受支持的ACK NAS CSI；为避免套用错误模板，禁止自动重建"
        return 1
    fi
    if [[ -z "$server" ]]; then
        log_error "te-nfs parameters.server为空，无法安全重建"
        return 1
    fi
    _confirm_ack_te_nfs_rebuild || return 1

    mkdir -p "$ARTIFACT_DIR"
    backup="$ARTIFACT_DIR/ack_te_nfs_before_rebuild.yaml"
    restore_manifest="$ARTIFACT_DIR/ack_te_nfs_restore.json"
    candidate_manifest="$ARTIFACT_DIR/ack_te_nfs_subpath.json"
    if ! kubectl get sc te-nfs -o json >"$backup"; then
        log_error "无法备份te-nfs，取消重建"
        return 1
    fi
    if ! jq '
        del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
            .metadata.generation, .metadata.selfLink, .metadata.managedFields,
            .metadata.annotations."kubectl.kubernetes.io/last-applied-configuration", .status)
    ' "$backup" >"$restore_manifest"; then
        log_error "无法生成可恢复的te-nfs备份，取消重建"
        return 1
    fi
    if ! jq '.parameters.volumeAs = "subpath"' "$restore_manifest" >"$candidate_manifest"; then
        log_error "无法生成te-nfs subpath候选清单，取消重建"
        return 1
    fi

    uid=$(jq -r '.metadata.uid // empty' "$backup")
    resource_version=$(jq -r '.metadata.resourceVersion // empty' "$backup")
    current_uid=$(kubectl get sc te-nfs -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    current_rv=$(kubectl get sc te-nfs -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null || true)
    if [[ -z "$uid" || -z "$resource_version" || "$uid" != "$current_uid" || "$resource_version" != "$current_rv" ]]; then
        log_error "te-nfs在确认期间发生变化，取消重建；请重新执行检查"
        return 1
    fi

    if ! kubectl delete sc te-nfs; then
        log_error "删除旧te-nfs失败，未执行创建；恢复物料：$restore_manifest"
        return 1
    fi
    if ! kubectl apply -f "$candidate_manifest"; then
        log_error "应用subpath版te-nfs失败；请执行 kubectl apply -f '$restore_manifest' 恢复"
        return 1
    fi

    volume_as=$(kubectl get sc te-nfs -o jsonpath='{.parameters.volumeAs}' 2>/dev/null || true)
    provisioner=$(kubectl get sc te-nfs -o jsonpath='{.provisioner}' 2>/dev/null || true)
    server=$(kubectl get sc te-nfs -o jsonpath='{.parameters.server}' 2>/dev/null || true)
    if [[ "$volume_as" != subpath || "$provisioner" != "$ACK_TE_NFS_EXPECTED_PROVISIONER" || "$server" != "$original_server" ]]; then
        log_error "重建后回读失败(volumeAs=${volume_as:-空}, provisioner=${provisioner:-空}, server=${server:-空})；请使用 $restore_manifest 人工恢复"
        return 1
    fi
    ACK_TE_NFS_REBUILT=true
    log_success "ACK te-nfs已重建并回读确认volumeAs=subpath；既有PV/PVC/Pod未被修改"
    return 0
}

ensure_nfs_storageclass() {
    local cloud_platform="$1" result_prefix="${2:-}"
    log_step "网络存储StorageClass就绪检查(te-nfs)"
    HUAWEI_TE_NFS_OUTCOME=""

    if kubectl get sc te-nfs &>/dev/null; then
        if [[ "$cloud_platform" == *alibaba* || "$cloud_platform" == *ali* ]]; then
            if ! ack_te_nfs_audit_and_repair; then
                record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "ACK te-nfs volumeAs不是subpath且未完成安全修复；已跳过依赖该SC的存储验证"
                return 1
            fi
        fi
        if [[ "$cloud_platform" == *huawei* ]]; then
            local configured_vpc configured_provisioner mismatch_reason rebuild_rc
            configured_vpc=$(kubectl get sc te-nfs -o jsonpath='{.parameters.everest\.io/share-access-to}' 2>/dev/null)
            configured_provisioner=$(kubectl get sc te-nfs -o jsonpath='{.provisioner}' 2>/dev/null)
            mismatch_reason=""
            [[ "$configured_provisioner" == everest-csi-provisioner ]] || mismatch_reason="provisioner=${configured_provisioner:-空}，预期everest-csi-provisioner"
            if get_huawei_cce_vpc_id && [[ "$configured_vpc" != "$HUAWEI_CCE_VPC_ID_RESOLVED" ]]; then
                mismatch_reason="${mismatch_reason:+${mismatch_reason}; }share-access-to=${configured_vpc:-空}，预期${HUAWEI_CCE_VPC_ID_RESOLVED}"
            elif [[ "$configured_provisioner" == everest-csi-provisioner && -z "$HUAWEI_CCE_VPC_ID_RESOLVED" ]]; then
                mismatch_reason="${mismatch_reason:+${mismatch_reason}; }无法取得可信VPC ID以校验share-access-to"
            fi
            if [[ -n "$mismatch_reason" ]]; then
                huawei_te_nfs_list_references || true
                log_warning "te-nfs 不符合华为CCE推荐文件存储模板(${mismatch_reason})"
                if [[ -n "$HUAWEI_TE_NFS_REFERENCES" ]]; then
                    log_warning "te-nfs 当前PV引用(PV|PVC|状态): ${HUAWEI_TE_NFS_REFERENCES}"
                fi
                log_warning "配置差异只作为风险披露；是否可用将由PVC动态供给、Pod挂载和读写验证裁决"
                select_huawei_te_nfs_action
                if [[ "$HUAWEI_TE_NFS_ACTION" != rebuild ]]; then
                    HUAWEI_TE_NFS_OUTCOME="reused"
                    log_warning "已沿用现有te-nfs；不会修改SC/PV/PVC/Pod，继续端到端可用性验证"
                    return 0
                fi
                if [[ -z "$HUAWEI_CCE_VPC_ID_RESOLVED" ]] && ! get_huawei_cce_vpc_id; then
                    capture_huawei_csi_nas_diagnostics warning
                    HUAWEI_TE_NFS_OUTCOME="reused"
                    log_error "无法取得可信VPC ID，不能重新初始化推荐SC；保留现有te-nfs并继续端到端验证"
                    return 0
                fi
                if [[ "$HUAWEI_CCE_VPC_ID_SOURCE" == manual ]]; then
                    capture_huawei_csi_nas_diagnostics warning
                    log_warning "已使用云管理员提供的HUAWEI_CCE_VPC_ID重新初始化te-nfs"
                fi
                rebuild_rc=0
                huawei_te_nfs_rebuild || rebuild_rc=$?
                case "$rebuild_rc" in
                0)
                    HUAWEI_TE_NFS_OUTCOME="rebuilt"
                    return 0
                    ;;
                2)
                    HUAWEI_TE_NFS_OUTCOME="fallback"
                    return 0
                    ;;
                *)
                    record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "推荐SC重新初始化及原SC恢复均失败，当前无可用同名te-nfs"
                    return 1
                    ;;
                esac
            fi
            HUAWEI_TE_NFS_OUTCOME="recommended"
            log_success "te-nfs VPC授权校验通过(csi-nas)"
        fi
        log_success "已存在网络存储StorageClass: te-nfs，无需创建"
        return 0
    fi

    if [[ "$cloud_platform" == *huawei* ]]; then
        if ! get_huawei_cce_vpc_id; then
            capture_huawei_csi_nas_diagnostics
            log_error "华为CCE文件存储前置检查失败: ${HUAWEI_CCE_VPC_ID_ERROR}"
            log_error "当前不存在te-nfs，无法沿用；请修复csi-nas后重试，或由云管理员提供 HUAWEI_CCE_VPC_ID"
            record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "未发现te-nfs且无法取得可信VPC ID，无法创建推荐SC"
            return 1
        fi
        if [[ "$HUAWEI_CCE_VPC_ID_SOURCE" == manual ]]; then
            capture_huawei_csi_nas_diagnostics warning
            log_warning "未能从csi-nas自动读取VPC ID，已使用云管理员提供的HUAWEI_CCE_VPC_ID创建te-nfs"
        fi
    fi

    if [[ "$cloud_platform" == *aws* ]]; then
        _aws_mark_storage_repair_needed "缺少te-nfs StorageClass"
        log_error "未发现te-nfs；AWS标准检查阶段不自动创建EFS，将在结果总览后提供storage_ready_for_existing_eks.sh入口"
        record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "未发现te-nfs；总览后可选择执行AWS存储准备脚本"
        return 1
    fi

    case $cloud_platform in
    *alibaba* | *ali*)
        log_error "未发现 te-nfs：阿里云ACK 的 te-nfs 需在云控制台(NAS)创建后由集群自动可见，请按下方模版在控制台创建对应 NAS 文件系统与 te-nfs SC(server/挂载点需替换为实际值):"
        cat <<'EOF' | tee -a "$LOG_FILE"
---------------- 阿里云ACK te-nfs.yaml (控制台侧创建, server 需替换为实际 NAS 挂载点) ----------------
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
mountOptions:
- nolock,tcp,noresvport
- vers=3
parameters:
  server: 121y67cz0q5i73b9p3t-kcv39.cn-hongkong.nas.aliyuncs.com:/te-nfs
  volumeAs: subpath
provisioner: nasplugin.csi.alibabacloud.com
reclaimPolicy: Retain
volumeBindingMode: Immediate
--------------------------------------------------------------------------------------------------
EOF
        record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "未发现 te-nfs，阿里ACK 需控制台创建 NAS 后重试，已打印模版"
        return 1
        ;;
    *tencent*)
        log_error "未发现 te-nfs：腾讯云TKE 的 te-nfs 需在云控制台(CFS)创建后由集群自动可见，请按下方模版在控制台创建对应 CFS 与 te-nfs SC(vpcid/subnetid/zone 等需替换为实际值):"
        cat <<'EOF' | tee -a "$LOG_FILE"
---------------- 腾讯云TKE te-nfs.yaml (腾讯云TKE te-nfs 需要在控制台侧创建, 如下是示例模版，vpcid/subnetid/zone 需替换为实际值) ----------------
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
parameters:
  pgroupid: pgroupbasic
  storagetype: SD
  subdir-share: "true"
  subnetid: subnet-REPLACE_ME
  vers: "3"
  vpcid: vpc-REPLACE_ME
  zone: REGION-AZ-REPLACE_ME
provisioner: com.tencent.cloud.csi.tcfs.te-nfs
reclaimPolicy: Retain
volumeBindingMode: Immediate
------------------------------------------------------------------------------------------------------
EOF
        record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "未发现 te-nfs，腾讯TKE 需控制台创建 CFS 后重试，已打印模版"
        return 1
        ;;
    *volc*)
        log_error "未发现 te-nfs：火山云VKE 的 te-nfs 需客户在控制台完成 CSI 安装与 NAS 文件系统创建后由集群自动可见，请按下方模版在控制台创建对应 NAS 与 te-nfs SC(fsId/server 需替换为实际值):"
        cat <<'EOF' | tee -a "$LOG_FILE"
---------------- 火山云VKE te-nfs.yaml (控制台侧创建, fsId/server 需替换为实际值) ----------------
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
mountOptions:
- nolock,proto=tcp,noresvport
- vers=3
parameters:
  ChargeType: PostPaid
  fsId: enas-REPLACE_ME
  fsType: Extreme
  server: NAS_SERVER_REPLACE_ME
  subPath: /
  volumeAs: subpath
provisioner: nas.csi.volcengine.com
reclaimPolicy: Retain
volumeBindingMode: Immediate
------------------------------------------------------------------------------------------------
EOF
        record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "未发现 te-nfs，火山VKE 需控制台安装CSI+创建NAS 后重试，已打印模版"
        return 1
        ;;
    *huawei*)
        cat <<EOF_HUAWEI_NFS | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
parameters:
  csi.storage.k8s.io/csi-driver-name: nas.csi.everest.io
  csi.storage.k8s.io/fstype: nfs
  everest.io/sfs-version: sfs3.0
  everest.io/share-access-level: rw
  everest.io/share-access-to: ${HUAWEI_CCE_VPC_ID_RESOLVED}
  everest.io/share-is-public: "false"
provisioner: everest-csi-provisioner
reclaimPolicy: Retain
volumeBindingMode: Immediate
EOF_HUAWEI_NFS
        ;;
    *google*)
        local gce_network
        if ! gce_network=$(get_gce_primary_network); then
            log_error "无法从GCE Metadata获取可信network；请到Google Cloud控制台确认network信息后，使用下方te-nfs.yaml手动创建"
            cat <<'EOF_GCP_NFS_MANUAL' | tee -a "$LOG_FILE"
---------------- GKE Filestore te-nfs.yaml (请到Google Cloud控制台确认network信息后替换占位符) ----------------
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
provisioner: filestore.csi.storage.gke.io
parameters:
  tier: enterprise
  multishare: "true"
  instance-storageclass-label: te-nfs
  max-volume-size: "128Gi"
  network: "<NETWORK_NAME>"
reclaimPolicy: Retain
allowVolumeExpansion: true
volumeBindingMode: Immediate
mountOptions:
- nolock
- hard
- timeo=600
- retrans=3
--------------------------------------------------------------------------------------------------------
EOF_GCP_NFS_MANUAL
            record_storageclass_result "$result_prefix" "网络存储SC就绪检查(te-nfs)" "FAIL" "无法从GCE Metadata取得可信network；已打印Google Cloud控制台确认后的手工创建模版"
            return 1
        fi

        log_info "创建 Google GKE 网络存储StorageClass: te-nfs (Filestore Enterprise Multishare)"
        cat <<EOF_GCP_NFS | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
provisioner: filestore.csi.storage.gke.io
parameters:
  tier: enterprise
  multishare: "true"
  instance-storageclass-label: te-nfs
  max-volume-size: "128Gi"
  network: "${gce_network}"
reclaimPolicy: Retain
allowVolumeExpansion: true
volumeBindingMode: Immediate
mountOptions:
- nolock
- hard
- timeo=600
- retrans=3
EOF_GCP_NFS
        ;;
    vmware | kvm | qemu | baremetal)
        # 内置K8S: nfs-provisioner, 模版自洽, 自动创建
        log_info "创建内置K8S 网络存储StorageClass: te-nfs (nfs-provisioner)"
        cat <<'EOF' | kubectl apply -f -
allowVolumeExpansion: true
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: te-nfs
mountOptions:
- vers=4.1
- retrans=2
- timeo=30
provisioner: nfs-provisioner
reclaimPolicy: Delete
volumeBindingMode: Immediate
EOF
        ;;
    *)
        log_error "未知云平台(${cloud_platform})，无法自动创建网络存储SC，请手动配置 te-nfs"
        record_result "网络存储SC就绪检查(te-nfs)" "FAIL" "未知云平台，未能验证te-nfs"
        return 1
        ;;
    esac

    # 验证创建结果(仅脚本侧自动创建的平台: 华为/内置K8S 会走到此)
    sleep 2
    if kubectl get sc te-nfs &>/dev/null; then
        log_success "网络存储StorageClass就绪: te-nfs"
        return 0
    else
        log_error "网络存储StorageClass(te-nfs)创建失败，请检查网络存储 CSI 插件是否正常运行"
        record_result "网络存储SC就绪检查(te-nfs)" "FAIL" "te-nfs 创建后未发现StorageClass，请检查网络存储 CSI 插件"
        return 1
    fi
}
# ==================== 端到端存储验证 (SC -> PVC -> Pod 挂载) ====================
# CSI 就绪性的唯一金标准是"真实建 PVC + 起挂载它的 Pod"(见下 verify_storage_e2e)。
# 此前按平台 grep 期望的 CSIDriver 对象名/controller/node DaemonSet 的预检查已删除:
#   StorageClass.provisioner(纯字符串)与 CSIDriver 对象解耦、无外键约束 —— 缺期望的
#   CSIDriver 对象不阻断动态供给(腾讯 TKE 实证: CFS-only 集群无 .cbs 对象, CBS PVC 照样
#   Bound 并被业务用 18 天), 按平台写死驱动/组件关键字的 grep 只增误报与噪声。
#   故不再做组件级预检查, 直接以端到端建 PVC 为准。
# 显式按 StorageClass 与 accessMode 验证存储，不回退至其他默认 SC。
# 单 Pod 读写用于验证 PVC 供给、挂载及实际可写性；RWX 跨节点共享由独立函数验证。
HISTORICAL_TEST_PV_CONFIRM_TIMEOUT=30
HISTORICAL_TEST_PV_DELETE_TIMEOUT=60
HISTORICAL_TEST_PVS=()

# 只识别固定Standard测试PVC，或由serverless_make_probe_id生成的精确Serverless测试PVC；
# 不使用宽泛的 Released/te-nfs 条件，避免触及业务卷。
historical_test_pv_is_candidate() {
    local pv="$1" data phase claim_ns claim_name storage_class csi_driver provisioner volume_handle sc_provisioner
    data=$(kubectl get pv "$pv" -o jsonpath='{.status.phase}|{.spec.claimRef.namespace}|{.spec.claimRef.name}|{.spec.storageClassName}|{.spec.csi.driver}|{.metadata.annotations.pv\.kubernetes\.io/provisioned-by}|{.spec.csi.volumeHandle}' 2>/dev/null) || return 1
    IFS='|' read -r phase claim_ns claim_name storage_class csi_driver provisioner volume_handle <<<"$data"

    [[ "$phase" == Released && "$claim_ns" == debug ]] || return 1
    case "$claim_name" in
    te-csi-check-disk-pvc | te-csi-check-nfs-pvc | te-csi-check-nfs-rwx-pvc) ;;
    *)
        [[ "$claim_name" =~ ^sl-(disk|nfs|nfs-shared|nfs-cross)-[0-9]+-[0-9]{6}-[0-9]+$ ]] || return 1
        ;;
    esac
    [[ "$storage_class" == te-disk || "$storage_class" == te-nfs ]] || return 1
    [[ -n "$csi_driver" && -n "$provisioner" && -n "$volume_handle" ]] || return 1
    sc_provisioner=$(kubectl get sc "$storage_class" -o jsonpath='{.provisioner}' 2>/dev/null) || return 1
    [[ "$provisioner" == "$sc_provisioner" ]] || return 1
    # Released PV 应无可用 PVC；若 PVC 仍存在，绝不作为历史残留处理。
    kubectl get pvc "$claim_name" -n "$claim_ns" &>/dev/null && return 1

    HISTORICAL_TEST_PV_CLAIM="${claim_ns}/${claim_name}"
    HISTORICAL_TEST_PV_STORAGE_CLASS="$storage_class"
    HISTORICAL_TEST_PV_CSI_DRIVER="$csi_driver"
    HISTORICAL_TEST_PV_VOLUME_HANDLE="$volume_handle"
    return 0
}

scan_historical_test_pvs() {
    local pv
    HISTORICAL_TEST_PVS=()
    for pv in $(kubectl get pv -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
        historical_test_pv_is_candidate "$pv" && HISTORICAL_TEST_PVS+=("$pv")
    done
}

cleanup_historical_test_pvs() {
    local pv answer elapsed cleaned=0 failed=0 skipped=0
    scan_historical_test_pvs
    if [[ ${#HISTORICAL_TEST_PVS[@]} -eq 0 ]]; then
        record_result "测试PV清理" "SKIP" "未发现符合精确门槛的历史测试PV"
        return 0
    fi

    log_warning "发现 ${#HISTORICAL_TEST_PVS[@]} 个历史测试残留PV，候选仅包含 Released/debug/Standard或Serverless测试命名白名单/CSI动态卷且PVC已不存在的资源："
    for pv in "${HISTORICAL_TEST_PVS[@]}"; do
        historical_test_pv_is_candidate "$pv" || continue
        log_warning "  - ${pv} claim=${HISTORICAL_TEST_PV_CLAIM} sc=${HISTORICAL_TEST_PV_STORAGE_CLASS} driver=${HISTORICAL_TEST_PV_CSI_DRIVER} volumeHandle=${HISTORICAL_TEST_PV_VOLUME_HANDLE}"
    done

    if [[ -t 0 ]]; then
        if read -r -t "$HISTORICAL_TEST_PV_CONFIRM_TIMEOUT" -p "是否清理以上历史测试PV？[Y/n]（${HISTORICAL_TEST_PV_CONFIRM_TIMEOUT}秒后默认清理）: " answer; then
            case "$answer" in
            n | N | no | NO | No)
                record_result "测试PV清理" "SKIP" "管理员选择跳过，候选数:${#HISTORICAL_TEST_PVS[@]}"
                return 0
                ;;
            y | Y | yes | YES | Yes | '') ;;
            *) log_warning "未识别的确认输入[${answer}]，按默认策略开始清理历史测试PV" ;;
            esac
        else
            log_warning "历史测试PV清理确认超时，按默认策略开始清理"
        fi
    else
        log_warning "检测到非交互执行环境，按默认策略开始清理历史测试PV"
    fi

    for pv in "${HISTORICAL_TEST_PVS[@]}"; do
        # 删除前再次获取并完整核验，防止扫描到删除之间资源状态变化。
        if ! historical_test_pv_is_candidate "$pv"; then
            ((skipped += 1))
            log_warning "历史测试PV[${pv}]在删除前未再满足门槛，已跳过"
            continue
        fi
        if ! kubectl patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null 2>&1; then
            ((failed += 1))
            log_error "历史测试PV[${pv}]无法切换为Delete，已保留"
            continue
        fi
        if ! kubectl delete pv "$pv" --ignore-not-found --wait=false >/dev/null 2>&1; then
            ((failed += 1))
            log_error "历史测试PV[${pv}]删除请求失败"
            continue
        fi
        elapsed=0
        while kubectl get pv "$pv" &>/dev/null; do
            if [[ $elapsed -ge $HISTORICAL_TEST_PV_DELETE_TIMEOUT ]]; then
                ((failed += 1))
                log_error "历史测试PV[${pv}]在删除请求后${HISTORICAL_TEST_PV_DELETE_TIMEOUT}s仍存在，请检查CSI回收"
                break
            fi
            sleep 2
            ((elapsed += 2))
        done
        if ! kubectl get pv "$pv" &>/dev/null; then
            ((cleaned += 1))
            log_success "历史测试PV已回收: ${pv}"
        fi
    done

    if [[ $failed -gt 0 ]]; then
        record_result "测试PV清理" "FAIL" "已清理:${cleaned}，跳过:${skipped}，失败:${failed}；详见日志"
        return 1
    fi
    record_result "测试PV清理" "PASS" "已清理:${cleaned}，跳过:${skipped}"
    return 0
}

# 所有正常结束路径都从这里收尾：先处理经严格门槛识别的历史测试 PV，再输出最终总览。
# 异常退出不调用该函数，避免在脚本中断时扩大删除范围。
finalize_availability_check() {
    local scope="${1:-Standard}"
    case "$scope" in
    Standard | Serverless | Hybrid) cleanup_historical_test_pvs || true ;;
    esac
    print_summary
}

_storage_e2e_cleanup() {
    local pvc="$1"
    shift
    local pod pv_name elapsed=0 reclaim_timeout="${STORAGE_PV_RECLAIM_TIMEOUT:-180}"
    pv_name=$(kubectl get pvc "$pvc" -n "$NAMESPACE" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
    for pod in "$@"; do
        kubectl delete pod "$pod" -n "$NAMESPACE" --force --grace-period=0 --ignore-not-found &>/dev/null
    done
    # 业务 StorageClass 保持 Retain，避免影响业务数据；仅脚本本次临时 PVC 已绑定的 PV
    # 在删除 PVC 前改为 Delete，使 CSI 回收动态创建的卷/Filestore share。
    if [[ -n "$pv_name" ]]; then
        if ! kubectl patch pv "$pv_name" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null 2>&1; then
            log_error "无法将临时探测PV ${pv_name} 切换为 Delete，已保留PVC ${pvc} 以避免产生 Released PV"
            return 1
        fi
    fi
    kubectl delete pvc "$pvc" -n "$NAMESPACE" --ignore-not-found &>/dev/null
    if [[ -z "$pv_name" ]]; then
        return 0
    fi
    while kubectl get pv "$pv_name" &>/dev/null; do
        if [[ $elapsed -ge $reclaim_timeout ]]; then
            log_error "临时探测PV ${pv_name} 在删除PVC ${pvc} 后${reclaim_timeout}s仍未回收，请检查CSI并手动处理"
            return 1
        fi
        sleep 2
        ((elapsed += 2))
    done
    log_success "临时存储探测PV已回收: ${pv_name}"
}

_storage_e2e_capture_diagnostics() {
    local pvc="$1" prefix="$2"
    shift 2
    local detail="${ARTIFACT_DIR}/describe_storage_${prefix}.txt" pod
    {
        echo "==== PVC ${pvc} ===="
        kubectl describe pvc "$pvc" -n "$NAMESPACE" 2>&1
        for pod in "$@"; do
            echo "==== Pod ${pod} ===="
            kubectl describe pod "$pod" -n "$NAMESPACE" 2>&1
        done
    } >"$detail"
    log_error "排查详情(describe)已存盘: ${detail}"
}

_apply_csi_check_pod() {
    # 参数: pod pvc image role test_label; role=reader 时强制与 writer 分布到不同节点。
    local pod="$1" pvc="$2" image="$3" role="${4:-single}" test_label="${5:-storage-e2e}"
    local affinity=""
    if [[ "$SERVERLESS_MODE" == "Hybrid" ]]; then
        affinity="
  affinity:
    nodeAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
        nodeSelectorTerms:
        - matchExpressions:
          - key: node.k8s.te/nodepool-name
            operator: Exists"
    fi
    if [[ "$role" == "reader" ]]; then
        if [[ -z "$affinity" ]]; then
            affinity="
  affinity:
"
        fi
        affinity="${affinity}
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchLabels:
            app: te-csi-check
            e2e-test: ${test_label}
            e2e-role: writer
        topologyKey: kubernetes.io/hostname"
    fi
    _ensure_artifact_dir
    local manifest="${ARTIFACT_DIR}/${pod}.yaml"
    cat >"$manifest" <<EOF_POD
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${NAMESPACE}
  labels:
    app: te-csi-check
    e2e-test: ${test_label}
    e2e-role: ${role}
spec:${affinity}
  containers:
  - name: csi-check
    image: ${image}
    command: ["/bin/sh", "-c", "sleep 3600"]
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${pvc}
  tolerations:
  - effect: NoSchedule
    key: node.k8s.te/billing-mode
    operator: Equal
    value: reserved
  - effect: NoSchedule
    key: node.k8s.te/billing-mode
    operator: Equal
    value: od
  - effect: NoSchedule
    key: node.k8s.te/billing-mode
    operator: Equal
    value: spot
  - effect: NoSchedule
    key: node.k8s.te/spec-tier
    operator: Equal
    value: large
EOF_POD
    kubectl apply -f "$manifest" >/dev/null 2>&1
}

_wait_for_storage_pod() {
    local pod="$1" timeout="${2:-240}" elapsed=0 interval=10
    STORAGE_WAIT_REASON=""
    while [[ $elapsed -lt $timeout ]]; do
        local phase wreason
        phase=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null)
        wreason=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)
        [[ "$phase" == "Running" ]] && return 0
        if [[ "$wreason" == "ErrImagePull" || "$wreason" == "ImagePullBackOff" ]]; then
            STORAGE_WAIT_REASON="image-pull-failed"
            log_error "${IMAGE_PULL_FAIL_HINT}"
            return 1
        fi
        sleep "$interval"
        ((elapsed += interval))
    done
    local pod_desc waiting_reason
    pod_desc=$(kubectl describe pod "$pod" -n "$NAMESPACE" 2>&1 || true)
    waiting_reason=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)
    if grep -qiE 'FailedMount|FailedAttachVolume' <<<"$pod_desc"; then
        STORAGE_WAIT_REASON="mount-failed"
    else
        STORAGE_WAIT_REASON="$(_classify_probe_failure "$waiting_reason" "$pod_desc")"
    fi
    return 1
}

verify_storage_e2e() {
    # 参数: StorageClass 类别 资源前缀 accessMode 失败附加提示。
    local storage_class="$1" category="$2" res_prefix="$3" access_mode="$4" extra_hint="${5:-}"
    local pvc_name="${res_prefix}-pvc" pod_name="${res_prefix}-pod" image="${NGINX_IMAGE}"
    local token="storage-e2e-${RUN_TS}-${RANDOM}" token_file="/data/.${res_prefix}-token"
    log_step "端到端存储验证(${category}: ${access_mode} PVC->Pod挂载->读写)"
    ensure_namespace

    if ! kubectl get sc "$storage_class" &>/dev/null; then
        log_warning "未发现目标StorageClass ${storage_class}，不回退至其他默认SC，跳过本项验证"
        return 1
    fi

    _storage_e2e_cleanup "$pvc_name" "$pod_name" || return 1
    _ensure_artifact_dir
    cat >"${ARTIFACT_DIR}/${pvc_name}.yaml" <<EOF_PVC
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc_name}
  namespace: ${NAMESPACE}
  labels:
    app: te-csi-check
    e2e-test: ${res_prefix}
spec:
  accessModes: [${access_mode}]
  storageClassName: ${storage_class}
  resources:
    requests:
      storage: ${E2E_PVC_SIZE}
EOF_PVC
    if ! kubectl apply -f "${ARTIFACT_DIR}/${pvc_name}.yaml" >/dev/null 2>&1; then
        log_error "创建${access_mode} PVC失败: ${pvc_name}"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$pod_name"
        return 1
    fi
    _apply_csi_check_pod "$pod_name" "$pvc_name" "$image" "single" "$res_prefix"

    if ! _wait_for_storage_pod "$pod_name"; then
        if [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
            log_error "${category} 探测镜像拉取失败，存储端到端未完成验证"
        else
            log_warning "${category} PVC未Bound或挂载Pod未Running"
        fi
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$pod_name"
        [[ -n "$extra_hint" ]] && log_error "  ${extra_hint}"
        _storage_e2e_cleanup "$pvc_name" "$pod_name"
        return 1
    fi

    if ! kubectl exec "$pod_name" -n "$NAMESPACE" -- sh -c "printf '%s\\n' '${token}' > '${token_file}'" >/dev/null 2>&1; then
        log_error "${category} Pod已挂载PVC但写入校验文件失败"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$pod_name"
        _storage_e2e_cleanup "$pvc_name" "$pod_name"
        return 1
    fi
    local read_token
    read_token=$(kubectl exec "$pod_name" -n "$NAMESPACE" -- sh -c "cat '${token_file}'" 2>/dev/null)
    if [[ "$read_token" != "$token" ]]; then
        log_error "${category} Pod已挂载PVC但读取校验文件失败"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$pod_name"
        _storage_e2e_cleanup "$pvc_name" "$pod_name"
        return 1
    fi

    log_success "${category}验证通过: ${storage_class}/${access_mode} PVC已挂载且单Pod读写成功"
    if ! _storage_e2e_cleanup "$pvc_name" "$pod_name"; then
        log_error "${category}验证通过后临时存储资源回收失败，本项按失败处理"
        return 1
    fi
    return 0
}

verify_ack_te_nfs_pvc_isolation() {
    local suffix="${PROBE_ID_SUFFIX:-$(date +'%H%M%S')-$$}"
    local pvc_a="ack-nfs-iso-a-${suffix}" pvc_b="ack-nfs-iso-b-${suffix}"
    local pod_a="ack-nfs-iso-a-${suffix}" pod_b="ack-nfs-iso-b-${suffix}"
    local prefix="ack-nfs-isolation-${suffix}" pv_a="" pv_b="" failed=0
    local created_a=false created_b=false pvc
    local marker_a="marker-a-${RUN_TS}-${RANDOM}" marker_b="marker-b-${RUN_TS}-${RANDOM}"

    log_step "ACK te-nfs PVC目录隔离验证(PVC-A/PVC-B不可互见)"
    ensure_namespace
    _ensure_artifact_dir
    for pvc in "$pvc_a" "$pvc_b"; do
        if kubectl get pvc "$pvc" -n "$NAMESPACE" &>/dev/null; then
            log_error "隔离测试资源名已存在，拒绝接管或清理: ${NAMESPACE}/${pvc}"
            failed=1
            break
        fi
        cat >"${ARTIFACT_DIR}/${pvc}.yaml" <<EOF_ACK_ISO_PVC
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc}
  namespace: ${NAMESPACE}
  labels:
    app: te-csi-check
    e2e-test: ${prefix}
    probe-run: ${PROBE_RUN_LABEL}
spec:
  accessModes: [ReadWriteMany]
  storageClassName: te-nfs
  resources:
    requests:
      storage: ${E2E_PVC_SIZE}
EOF_ACK_ISO_PVC
        if ! kubectl create -f "${ARTIFACT_DIR}/${pvc}.yaml" >/dev/null 2>&1; then
            log_error "创建ACK te-nfs隔离验证PVC失败: ${pvc}"
            failed=1
            break
        fi
        if [[ "$pvc" == "$pvc_a" ]]; then created_a=true; else created_b=true; fi
    done

    if [[ $failed -eq 0 ]]; then
        _apply_csi_check_pod "$pod_a" "$pvc_a" "$NGINX_IMAGE" "isolation-a" "$prefix" || failed=1
        _apply_csi_check_pod "$pod_b" "$pvc_b" "$NGINX_IMAGE" "isolation-b" "$prefix" || failed=1
    fi
    if [[ $failed -eq 0 ]] && { ! _wait_for_storage_pod "$pod_a" || ! _wait_for_storage_pod "$pod_b"; }; then
        log_error "ACK te-nfs隔离验证Pod未全部Running"
        _storage_e2e_capture_diagnostics "$pvc_a" "$prefix-a" "$pod_a"
        _storage_e2e_capture_diagnostics "$pvc_b" "$prefix-b" "$pod_b"
        failed=1
    fi
    if [[ $failed -eq 0 ]]; then
        pv_a=$(kubectl get pvc "$pvc_a" -n "$NAMESPACE" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
        pv_b=$(kubectl get pvc "$pvc_b" -n "$NAMESPACE" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
        if [[ -z "$pv_a" || -z "$pv_b" || "$pv_a" == "$pv_b" ]]; then
            log_error "PVC-A/PVC-B未绑定到两个不同PV(PV-A=${pv_a:-空}, PV-B=${pv_b:-空})"
            failed=1
        fi
    fi
    if [[ $failed -eq 0 ]] && ! kubectl exec "$pod_a" -n "$NAMESPACE" -- sh -c "printf '%s\\n' '$marker_a' > /data/.ack-nfs-isolation-a" >/dev/null 2>&1; then
        log_error "PVC-A写入隔离标记失败"
        failed=1
    fi
    if [[ $failed -eq 0 ]] && ! kubectl exec "$pod_b" -n "$NAMESPACE" -- sh -c 'test ! -e /data/.ack-nfs-isolation-a' >/dev/null 2>&1; then
        log_error "隔离验证失败：PVC-B能够看到PVC-A文件，当前te-nfs仍存在目录共享/写入覆盖风险"
        failed=1
    fi
    if [[ $failed -eq 0 ]] && ! kubectl exec "$pod_b" -n "$NAMESPACE" -- sh -c "printf '%s\\n' '$marker_b' > /data/.ack-nfs-isolation-b" >/dev/null 2>&1; then
        log_error "PVC-B写入隔离标记失败"
        failed=1
    fi
    if [[ $failed -eq 0 ]] && ! kubectl exec "$pod_a" -n "$NAMESPACE" -- sh -c 'test ! -e /data/.ack-nfs-isolation-b' >/dev/null 2>&1; then
        log_error "隔离验证失败：PVC-A能够看到PVC-B文件，当前te-nfs仍存在目录共享/写入覆盖风险"
        failed=1
    fi

    # 两个PVC分别按本轮实际PV回收；任一回收失败都不能宣称验证通过。
    if $created_a; then _storage_e2e_cleanup "$pvc_a" "$pod_a" || failed=1; fi
    if $created_b; then _storage_e2e_cleanup "$pvc_b" "$pod_b" || failed=1; fi
    if [[ $failed -ne 0 ]]; then
        log_error "ACK te-nfs PVC目录隔离验证未通过或测试资源未完整回收"
        return 1
    fi
    log_success "ACK te-nfs PVC目录隔离验证通过：两个PVC绑定不同PV且文件双向不可见"
    return 0
}

verify_nfs_rwx_cross_node() {
    # 参数: StorageClass 资源前缀 失败附加提示。调用方负责确保至少两个可调度节点。
    local storage_class="$1" res_prefix="$2" extra_hint="${3:-}"
    local pvc_name="${res_prefix}-pvc" writer="${res_prefix}-writer" reader="${res_prefix}-reader" image="${NGINX_IMAGE}"
    local token="rwx-e2e-${RUN_TS}-${RANDOM}" token_file="/data/.${res_prefix}-token"
    local writer_node reader_node read_token
    log_step "端到端存储验证(文件存储 te-nfs: RWX跨节点共享读写)"
    ensure_namespace

    _storage_e2e_cleanup "$pvc_name" "$writer" "$reader" || return 1
    _ensure_artifact_dir
    cat >"${ARTIFACT_DIR}/${pvc_name}.yaml" <<EOF_RWX_PVC
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc_name}
  namespace: ${NAMESPACE}
  labels:
    app: te-csi-check
    e2e-test: ${res_prefix}
spec:
  accessModes: [ReadWriteMany]
  storageClassName: ${storage_class}
  resources:
    requests:
      storage: ${E2E_PVC_SIZE}
EOF_RWX_PVC
    if ! kubectl apply -f "${ARTIFACT_DIR}/${pvc_name}.yaml" >/dev/null 2>&1; then
        log_error "创建RWX跨节点验证PVC失败: ${pvc_name}"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        return 1
    fi

    _apply_csi_check_pod "$writer" "$pvc_name" "$image" "writer" "$res_prefix"
    if ! _wait_for_storage_pod "$writer"; then
        if [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
            log_error "RWX Writer探测镜像拉取失败，存储端到端未完成验证"
        else
            log_error "RWX Writer Pod未能挂载并启动"
        fi
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        [[ -n "$extra_hint" ]] && log_error "  ${extra_hint}"
        _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"
        return 1
    fi
    writer_node=$(kubectl get pod "$writer" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
    if ! kubectl exec "$writer" -n "$NAMESPACE" -- sh -c "printf '%s\\n' '${token}' > '${token_file}'" >/dev/null 2>&1; then
        log_error "RWX Writer Pod挂载成功但写入共享文件失败"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"
        return 1
    fi

    _apply_csi_check_pod "$reader" "$pvc_name" "$image" "reader" "$res_prefix"
    if ! _wait_for_storage_pod "$reader"; then
        if [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
            log_error "RWX Reader探测镜像拉取失败，存储端到端未完成验证"
        else
            log_error "RWX Reader Pod未能在不同节点挂载并启动"
        fi
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        [[ -n "$extra_hint" ]] && log_error "  ${extra_hint}"
        _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"
        return 1
    fi
    reader_node=$(kubectl get pod "$reader" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
    if [[ -z "$writer_node" || -z "$reader_node" || "$writer_node" == "$reader_node" ]]; then
        log_error "RWX Writer/Reader未分布到不同节点(writer=${writer_node:-未知}, reader=${reader_node:-未知})"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"
        return 1
    fi
    read_token=$(kubectl exec "$reader" -n "$NAMESPACE" -- sh -c "cat '${token_file}'" 2>/dev/null)
    if [[ "$read_token" != "$token" ]]; then
        log_error "RWX Reader未读取到Writer写入的正确内容，跨节点共享读写失败"
        _storage_e2e_capture_diagnostics "$pvc_name" "$res_prefix" "$writer" "$reader"
        _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"
        return 1
    fi

    log_success "te-nfs RWX跨节点共享验证通过: Writer=${writer_node}, Reader=${reader_node}"
    if ! _storage_e2e_cleanup "$pvc_name" "$writer" "$reader"; then
        log_error "te-nfs RWX跨节点共享验证通过后临时存储资源回收失败，本项按失败处理"
        return 1
    fi
    return 0
}

# ==================== 云平台特性检查函数(CSI 之外的平台专属附加项) ====================
_kyverno_version_lt() {
    local left="${1#v}" right="${2#v}"
    local l_major l_minor l_patch r_major r_minor r_patch
    IFS=. read -r l_major l_minor l_patch <<<"$left"
    IFS=. read -r r_major r_minor r_patch <<<"$right"
    l_patch="${l_patch:-0}"
    r_patch="${r_patch:-0}"
    ((10#$l_major < 10#$r_major)) && return 0
    ((10#$l_major > 10#$r_major)) && return 1
    ((10#$l_minor < 10#$r_minor)) && return 0
    ((10#$l_minor > 10#$r_minor)) && return 1
    ((10#$l_patch < 10#$r_patch))
}

_kyverno_server_version() {
    local version_json server_version
    version_json=$(kubectl version -o json 2>/dev/null) || return 1
    server_version=$(printf '%s\n' "$version_json" | grep -oE '"gitVersion": *"v[0-9]+\.[0-9]+(\.[0-9]+)?[^" ]*"' | tail -1 | grep -oE 'v[0-9]+\.[0-9]+(\.[0-9]+)?')
    [[ "$server_version" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || return 1
    printf '%s\n' "$server_version"
}

_kyverno_collect_images() {
    KYVERNO_POD_COUNT=0
    KYVERNO_IMAGES=()
    local namespace rows pod images image
    for namespace in te-system kube-system; do
        # te-system 不是所有集群都安装；命名空间不存在不代表查询异常。
        kubectl get namespace "$namespace" &>/dev/null || continue
        rows=$(kubectl get pods -n "$namespace" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.containers[*]}{.image}{" "}{end}{"\n"}{end}' 2>/dev/null) || return 1
        while IFS=$'\t' read -r pod images; do
            [[ "$pod" == *kyverno* ]] || continue
            ((KYVERNO_POD_COUNT++))
            if [[ -z "${images// /}" ]]; then
                KYVERNO_IMAGES+=("${namespace}/${pod}:<未发现常规容器镜像>")
                continue
            fi
            for image in $images; do
                KYVERNO_IMAGES+=("${namespace}/${pod}:${image}")
            done
        done <<<"$rows"
    done
}

_kyverno_image_version() {
    local image="$1"
    if [[ "$image" =~ :v?([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        printf '%s.%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        return 0
    fi
    return 1
}

TA_ADMIN_BIN="${TA_ADMIN_BIN:-/data/app/.admin_manager_ta/ta-admin}"

run_kyverno_reinstall() {
    "$TA_ADMIN_BIN" te_k8s install -name kyverno
}

check_kyverno_compatibility() {
    local required_k8s="1.34.0" required_kyverno="1.18.0"
    local reinstall_command="${TA_ADMIN_BIN} te_k8s install -name kyverno"
    local server_version image_ref image version versions_display="" needs_reinstall=false unparseable=false

    log_step "Kyverno K8S兼容性检查"
    if ! _kyverno_collect_images; then
        log_warning "无法查询 te-system/kube-system 中的 Kyverno Pod，无法确认 Kyverno 兼容性"
        record_result "Kyverno K8S兼容性检查" "WARN" "查询目标命名空间失败，未将其误判为未安装"
        return 0
    fi
    if [[ "$KYVERNO_POD_COUNT" -eq 0 ]]; then
        log_info "未发现预装 Kyverno Pod，跳过兼容性检查"
        record_result "Kyverno K8S兼容性检查" "SKIP" "te-system/kube-system 未发现名称含 kyverno 的 Pod"
        return 0
    fi
    if ! server_version=$(_kyverno_server_version); then
        log_warning "已发现 ${KYVERNO_POD_COUNT} 个 Kyverno Pod，但无法获取 Kubernetes 服务端版本，未执行重装"
        record_result "Kyverno K8S兼容性检查" "WARN" "已发现Kyverno但无法确认Kubernetes版本，未自动重装"
        return 0
    fi

    for image_ref in "${KYVERNO_IMAGES[@]}"; do
        image="${image_ref#*:}" # 去掉 namespace/pod 前缀；镜像仓库端口不会影响末尾 tag 解析。
        if version=$(_kyverno_image_version "$image"); then
            versions_display="${versions_display} ${image_ref}=${version}"
            if _kyverno_version_lt "$version" "$required_kyverno"; then
                needs_reinstall=true
            fi
        else
            versions_display="${versions_display} ${image_ref}=未解析"
            unparseable=true
        fi
    done

    if _kyverno_version_lt "$server_version" "$required_k8s"; then
        log_success "Kyverno兼容性检查通过: Kubernetes ${server_version} < v${required_k8s}，无需因版本阈值重装；发现镜像:${versions_display# }"
        record_result "Kyverno K8S兼容性检查" "PASS" "Kubernetes ${server_version}低于v${required_k8s}，未重装；镜像:${versions_display# }"
        return 0
    fi

    if $needs_reinstall || $unparseable; then
        if $unparseable; then
            log_warning "Kyverno镜像版本存在无法解析项；Kubernetes ${server_version} >= v${required_k8s}，执行重装兜底：${versions_display# }"
        else
            log_warning "发现 Kyverno 版本低于 v${required_kyverno}；Kubernetes ${server_version} >= v${required_k8s}，执行重装：${versions_display# }"
        fi
        if run_kyverno_reinstall; then
            log_success "Kyverno重装完成，已满足 Kubernetes ${server_version} 的兼容性处理要求"
            record_result "Kyverno K8S兼容性检查" "PASS" "已执行Kyverno重装；Kubernetes=${server_version}；镜像:${versions_display# }"
        else
            log_error "Kyverno重装失败，请手动执行：${reinstall_command}"
            record_result "Kyverno K8S兼容性检查" "FAIL" "自动重装失败；请手动执行: ${reinstall_command}"
        fi
        return 0
    fi

    log_success "Kyverno兼容性检查通过: Kubernetes ${server_version}，全部已解析镜像版本不低于 v${required_kyverno}：${versions_display# }"
    record_result "Kyverno K8S兼容性检查" "PASS" "Kubernetes=${server_version}；全部Kyverno镜像>=v${required_kyverno}"
}

check_tencent_cloud_features() {
    echo "当前云平台：腾讯云(TKE)，开始执行特性检查"

    log_info "检查imc-operator镜像缓存插件..."
    if inspect_tencent_imc_operator; then
        log_success "$TENCENT_IMC_DETAIL"
    else
        log_warning "$TENCENT_IMC_DETAIL"
        log_info "参考文档: https://cloud.tencent.com/document/product/457/78134"
    fi
}

_aws_mark_storage_repair_needed() {
    local reason="$1"
    AWS_STORAGE_REPAIR_NEEDED=true
    case ";${AWS_STORAGE_REPAIR_REASONS};" in
    *";${reason};"*) ;;
    *) AWS_STORAGE_REPAIR_REASONS="${AWS_STORAGE_REPAIR_REASONS:+${AWS_STORAGE_REPAIR_REASONS};}${reason}" ;;
    esac
}

_aws_interactive_tty_available() {
    [[ -t 0 && -r /dev/tty ]]
}

_aws_confirm_short_yes() {
    local prompt="$1" confirmation=""
    _aws_interactive_tty_available || return 1
    printf "%b" "${YELLOW}${BOLD}${prompt}${NC}" >/dev/tty
    read -r -t "$AWS_SPECIAL_ACTION_TIMEOUT" confirmation </dev/tty || confirmation=""
    [[ "$confirmation" == "Y" || "$confirmation" == "y" ]]
}

_aws_confirm_full_yes() {
    local prompt="$1" confirmation=""
    _aws_interactive_tty_available || return 1
    printf "%b" "${YELLOW}${BOLD}${prompt}${NC}" >/dev/tty
    read -r confirmation </dev/tty || confirmation=""
    [[ "$confirmation" == "yes" ]]
}

_download_and_run_aws_tool() {
    local script_name="$1" expected_sha256="${2:-}" script_path script_url rc actual_sha256
    case "$script_name" in
    auto_build_nodepool.sh | storage_ready_for_existing_eks.sh) ;;
    *)
        log_error "拒绝执行未授权的AWS工具: ${script_name}"
        return 1
        ;;
    esac

    script_path="/tmp/thinkingai/${script_name}"
    case "$script_name" in
    auto_build_nodepool.sh) script_url="$AWS_AUTO_BUILD_NODEPOOL_URL" ;;
    *) script_url="${AWS_TOOL_BASE_URL}/${script_name}" ;;
    esac
    mkdir -p /tmp/thinkingai || {
        log_error "无法创建AWS工具临时目录: /tmp/thinkingai"
        return 1
    }
    if ! wget -q -O "$script_path" "$script_url"; then
        log_error "${script_name} 下载失败；可手动下载并执行: wget -O ${script_path} ${script_url} && bash ${script_path}"
        return 1
    fi
    if [[ ! -s "$script_path" ]]; then
        log_error "${script_name} 下载内容为空，拒绝执行: ${script_url}"
        return 1
    fi
    if [[ -n "$expected_sha256" ]]; then
        if ! command -v sha256sum >/dev/null 2>&1; then
            log_error "缺少sha256sum，无法校验高权限AWS工具完整性，拒绝执行: ${script_name}"
            return 1
        fi
        actual_sha256="$(sha256sum "$script_path" 2>/dev/null | awk '{print $1}')"
        if [[ "$actual_sha256" != "$expected_sha256" ]]; then
            log_error "${script_name} SHA256校验失败，拒绝执行"
            log_error "期望: ${expected_sha256}"
            log_error "实际: ${actual_sha256:-读取失败}"
            return 1
        fi
        log_success "${script_name} SHA256校验通过"
    fi
    if ! bash -n "$script_path"; then
        log_error "${script_name} Bash语法检查失败，拒绝执行: ${script_path}"
        return 1
    fi
    log_info "${script_name} 已下载并通过Bash语法检查，开始执行"
    bash "$script_path"
    rc=$?
    if [[ "$script_name" == "auto_build_nodepool.sh" && $rc -eq $AWS_NODEPOOL_CANCELLED_RC ]]; then
        log_warning "管理员已在auto_build_nodepool.sh中取消目标EKS操作；未执行节点组创建，返回AWS EKS操作类型选择"
        return "$AWS_NODEPOOL_CANCELLED_RC"
    fi
    if [[ $rc -ne 0 ]]; then
        log_error "${script_name} 执行失败(退出码:${rc})；请检查上述输出，或手动执行: bash ${script_path}"
        return "$rc"
    fi
    log_success "${script_name} 执行完成"
    return 0
}

_aws_read_nodepool_action() {
    local answer=""
    printf "%b" "${YELLOW}${BOLD}请选择本次AWS EKS环境操作类型：\n  1. 新建或补充NodePool\n  2. 检查现有NodePool及EKS可用性\n请输入选项[1-2]（${AWS_SPECIAL_ACTION_TIMEOUT}秒后按安全策略处理）: ${NC}" >/dev/tty
    read -r -t "$AWS_SPECIAL_ACTION_TIMEOUT" answer </dev/tty || return 1
    printf '%s\n' "$answer"
}

_aws_select_nodepool_action() {
    local nodepool_count="$1" attempt answer
    AWS_NODEPOOL_ACTION=""
    if ! _aws_interactive_tty_available; then
        if [[ "$nodepool_count" -gt 0 ]]; then
            AWS_NODEPOOL_ACTION="check"
            log_info "当前为非交互式运行且已存在NodePool，默认检查现有Karpenter NodePool可用性"
            return 0
        fi
        log_error "当前为非交互式运行且NodePool数量为0；未获得高权限创建授权，本轮停止"
        return 1
    fi
    for ((attempt = 1; attempt <= AWS_NODEPOOL_ACTION_MAX_ATTEMPTS; attempt++)); do
        answer="$(_aws_read_nodepool_action)" || answer=""
        case "$answer" in
        1)
            AWS_NODEPOOL_ACTION="create"
            return 0
            ;;
        2)
            AWS_NODEPOOL_ACTION="check"
            return 0
            ;;
        "")
            if [[ "$nodepool_count" -gt 0 ]]; then
                AWS_NODEPOOL_ACTION="check"
                log_info "交互输入超时，已存在NodePool，默认进入现有NodePool可用性检查"
                return 0
            fi
            log_error "交互输入超时且NodePool数量为0；未创建资源，本轮停止"
            return 1
            ;;
        *) log_warning "无效选项，仅接受1或2（剩余 $((AWS_NODEPOOL_ACTION_MAX_ATTEMPTS - attempt)) 次）" ;;
        esac
    done
    if [[ "$nodepool_count" -gt 0 ]]; then
        AWS_NODEPOOL_ACTION="check"
        log_info "连续${AWS_NODEPOOL_ACTION_MAX_ATTEMPTS}次输入无效，已存在NodePool，默认进入可用性检查"
        return 0
    fi
    log_error "连续${AWS_NODEPOOL_ACTION_MAX_ATTEMPTS}次输入无效且NodePool数量为0；未创建资源，本轮停止"
    return 1
}

_aws_nodepool_inventory_json() {
    local output
    output="$(kubectl get nodepools.karpenter.sh -o json 2>&1)" || {
        log_error "NodePool资源查询失败，不能误判为零对象: ${output}"
        return 1
    }
    jq -e '.items | type == "array"' >/dev/null 2>&1 <<<"$output" || {
        log_error "NodePool查询结果不是合法items数组，拒绝继续"
        return 1
    }
    printf '%s\n' "$output"
}

_aws_kube_identity() {
    local context server
    context="$(kubectl config current-context 2>/dev/null)" || return 1
    server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)" || return 1
    [[ -n "$context" && -n "$server" ]] || return 1
    printf '%s|%s\n' "$context" "$server"
}

_aws_print_nodepool_inventory() {
    local inventory="$1" name ready nodeclass nodeclass_ready
    if [[ "$(jq '.items | length' <<<"$inventory")" -eq 0 ]]; then
        log_warning "当前未发现Karpenter NodePool业务节点池资源"
        return 0
    fi
    log_info "当前Karpenter NodePool资源："
    while IFS=$'\t' read -r name ready nodeclass; do
        [[ -n "$name" ]] || continue
        if [[ -z "$nodeclass" ]]; then
            nodeclass_ready="Missing"
        else
            nodeclass_ready="$(kubectl get ec2nodeclasses.karpenter.k8s.aws "$nodeclass" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready")][-1].status // "Unknown"' 2>/dev/null || echo Missing)"
        fi
        log_info "  NodePool ${name}  Ready=${ready:-Unknown}  EC2NodeClass=${nodeclass:-<unset>}  Ready=${nodeclass_ready:-Unknown}"
    done < <(jq -r '.items[] | [.metadata.name, ([.status.conditions[]? | select(.type=="Ready")][-1].status // "Unknown"), (.spec.template.spec.nodeClassRef.name // "")] | @tsv' <<<"$inventory")
}

_aws_wait_nodepool_resources_ready() {
    local before_names="${1:-}" t=0 inventory count pending name ready nodeclass nodeclass_ready target_names current_names new_names candidate
    while [[ $t -lt $AWS_NODEPOOL_READY_TIMEOUT ]]; do
        inventory="$(_aws_nodepool_inventory_json)" || return 1
        count="$(jq '.items | length' <<<"$inventory")"
        pending=""
        if [[ "$count" -gt 0 ]]; then
            current_names="$(jq -r '.items[].metadata.name' <<<"$inventory" | sort -u)"
            new_names=""
            while IFS= read -r candidate; do
                [[ -n "$candidate" ]] || continue
                grep -Fxq "$candidate" <<<"$before_names" || new_names="${new_names}${new_names:+$'\n'}${candidate}"
            done <<<"$current_names"
            if [[ -z "$new_names" ]]; then
                log_warning "auto_build_nodepool.sh执行完成，但本轮未发现新增NodePool；不将存量Ready资源记为创建成功"
                _aws_print_nodepool_inventory "$inventory"
                return 2
            fi
            target_names="$new_names"
            while IFS=$'\t' read -r name ready nodeclass; do
                [[ -n "$name" ]] || continue
                grep -Fxq "$name" <<<"$target_names" || continue
                if [[ "$ready" != "True" || -z "$nodeclass" ]]; then
                    pending="${pending}${name}(NodePool=${ready:-Unknown},EC2NodeClass=${nodeclass:-unset}) "
                    continue
                fi
                nodeclass_ready="$(kubectl get ec2nodeclasses.karpenter.k8s.aws "$nodeclass" -o json 2>/dev/null | jq -r '[.status.conditions[]? | select(.type=="Ready")][-1].status // "Unknown"' 2>/dev/null || echo Missing)"
                [[ "$nodeclass_ready" == "True" ]] || pending="${pending}${name}(EC2NodeClass ${nodeclass}=${nodeclass_ready:-Unknown}) "
            done < <(jq -r '.items[] | [.metadata.name, ([.status.conditions[]? | select(.type=="Ready")][-1].status // "Unknown"), (.spec.template.spec.nodeClassRef.name // "")] | @tsv' <<<"$inventory")
            if [[ -z "$pending" ]]; then
                log_success "本轮新增的Karpenter NodePool与EC2NodeClass回读全部Ready；继续本轮标准检查"
                _aws_print_nodepool_inventory "$inventory"
                return 0
            fi
        else
            pending="仍无NodePool资源"
        fi
        log_info "等待Karpenter资源Ready（${t}/${AWS_NODEPOOL_READY_TIMEOUT}s）: ${pending}"
        sleep 6
        ((t += 6))
    done
    log_error "Karpenter NodePool/EC2NodeClass未在${AWS_NODEPOOL_READY_TIMEOUT}秒内全部Ready，本轮停止"
    return 1
}

check_aws_nodepool_gate() {
    local crd_output inventory nodepool_count before_names kube_identity_before kube_identity_after tool_rc ready_rc

    if ! crd_output=$(kubectl get crd nodepools.karpenter.sh -o name 2>&1); then
        if [[ "$crd_output" == *"NotFound"* || "$crd_output" == *"not found"* ]]; then
            log_error "未发现Karpenter NodePool CRD(nodepools.karpenter.sh)，当前EKS尚不具备标准节点组能力；请先确认Karpenter安装状态"
            record_result "AWS EKS NodePool前置检查" "FAIL" "缺少nodepools.karpenter.sh CRD，不进入节点组创建脚本"
        else
            log_error "无法查询Karpenter NodePool CRD，不能将权限或连接错误误判为无节点组: ${crd_output}"
            record_result "AWS EKS NodePool前置检查" "FAIL" "CRD查询失败，请检查kubeconfig及RBAC get crd权限"
        fi
        return 1
    fi

    while true; do
        if ! inventory="$(_aws_nodepool_inventory_json)"; then
            record_result "AWS EKS NodePool前置检查" "FAIL" "NodePool查询失败，请检查RBAC get nodepools权限"
            return 1
        fi
        nodepool_count="$(jq '.items | length' <<<"$inventory")"
        before_names="$(jq -r '.items[].metadata.name' <<<"$inventory" | sort -u)"
        _aws_print_nodepool_inventory "$inventory"
        if ! _aws_select_nodepool_action "$nodepool_count"; then
            record_result "AWS EKS NodePool操作入口" "FAIL" "未获得创建授权且当前无可检查NodePool；本轮停止"
            return 1
        fi

        if [[ "$AWS_NODEPOOL_ACTION" == "check" ]]; then
            record_result "AWS EKS节点组操作模式" "PASS" "检查现有Karpenter NodePool可用性"
            if [[ "$nodepool_count" -eq 0 ]]; then
                log_warning "当前无Karpenter NodePool；管理员已明确选择继续，规划内节点池调度项预计失败，但仍收集完整诊断"
            fi
            return 0
        fi

        kube_identity_before="$(_aws_kube_identity)" || {
            log_error "无法冻结创建前Kubernetes context/API Server身份，拒绝执行高权限节点组创建"
            return 1
        }
        tool_rc=0
        _download_and_run_aws_tool "auto_build_nodepool.sh" "$AWS_AUTO_BUILD_NODEPOOL_SHA256" || tool_rc=$?
        if [[ $tool_rc -eq $AWS_NODEPOOL_CANCELLED_RC ]]; then
            log_info "节点组创建已取消，请重新选择本次AWS EKS环境操作类型"
            continue
        fi
        if [[ $tool_rc -ne 0 ]]; then
            record_result "AWS EKS NodePool创建入口" "FAIL" "auto_build_nodepool.sh下载、完整性校验或执行失败"
            return 1
        fi
        record_result "AWS EKS节点组操作模式" "PASS" "新建或补充Karpenter NodePool"
        kube_identity_after="$(_aws_kube_identity)" || {
            log_error "无法读取创建后Kubernetes context/API Server身份，本轮停止"
            return 1
        }
        if [[ "$kube_identity_after" != "$kube_identity_before" ]]; then
            log_error "节点组创建前后Kubernetes目标发生漂移，拒绝继续标准检查"
            log_error "创建前: ${kube_identity_before}"
            log_error "创建后: ${kube_identity_after}"
            return 1
        fi
        ready_rc=0
        _aws_wait_nodepool_resources_ready "$before_names" || ready_rc=$?
        if [[ $ready_rc -eq 2 ]]; then
            record_result "AWS EKS NodePool创建后验收" "WARN" "创建脚本成功返回，但本轮未发现新增NodePool；按现有NodePool继续标准检查"
            return 0
        fi
        if [[ $ready_rc -ne 0 ]]; then
            record_result "AWS EKS NodePool创建后验收" "FAIL" "本轮新增NodePool或EC2NodeClass未Ready"
            return 1
        fi
        record_result "AWS EKS NodePool创建后验收" "PASS" "本轮新增NodePool与EC2NodeClass已Ready；继续标准检查"
        return 0
    done
}

check_aws_consolidation_policy() {
    local lines name policy display
    AWS_CONSOLIDATION_CANDIDATES=""
    if ! lines=$(kubectl get nodepools.karpenter.sh -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.disruption.consolidationPolicy}{"\n"}{end}' 2>&1); then
        log_error "无法审计NodePool consolidationPolicy: ${lines}"
        record_result "AWS NodePool驱逐策略检查" "FAIL" "NodePool策略查询失败"
        return 1
    fi
    while IFS=$'\t' read -r name policy; do
        [[ -n "$name" ]] || continue
        display="${policy:-<unset>}"
        log_info "NodePool ${name} consolidationPolicy=${display}"
        if [[ "$policy" == "WhenEmptyOrUnderutilized" ]]; then
            AWS_CONSOLIDATION_CANDIDATES="${AWS_CONSOLIDATION_CANDIDATES:+${AWS_CONSOLIDATION_CANDIDATES} }${name}"
        fi
    done <<<"$lines"
    if [[ -n "$AWS_CONSOLIDATION_CANDIDATES" ]]; then
        log_warning "发现可能驱逐在用Pod的NodePool策略，候选: ${AWS_CONSOLIDATION_CANDIDATES}"
        record_result "AWS NodePool驱逐策略检查" "WARN" "WhenEmptyOrUnderutilized候选:${AWS_CONSOLIDATION_CANDIDATES}"
    else
        record_result "AWS NodePool驱逐策略检查" "PASS" "未发现WhenEmptyOrUnderutilized策略"
    fi
}

check_aws_cloud_features() {
    log_info "当前云平台：AWS(EKS)，执行只读特性检查"
    kubectl get csidriver ebs.csi.aws.com >/dev/null 2>&1 || _aws_mark_storage_repair_needed "缺少EBS CSI Driver"
    kubectl get csidriver efs.csi.aws.com >/dev/null 2>&1 || _aws_mark_storage_repair_needed "缺少EFS CSI Driver"
    check_aws_consolidation_policy || true
}

run_aws_postcheck_actions() {
    local name current actual failed=0
    if $AWS_STORAGE_REPAIR_NEEDED; then
        log_warning "AWS存储未就绪: ${AWS_STORAGE_REPAIR_REASONS}"
        if _aws_confirm_short_yes "是否下载执行 storage_ready_for_existing_eks.sh？输入 Y/y 确认（${AWS_SPECIAL_ACTION_TIMEOUT}秒后跳过）: "; then
            _download_and_run_aws_tool "storage_ready_for_existing_eks.sh" || true
            log_info "AWS存储处理后请重新运行本检查脚本，以端到端PVC/Pod验证为准"
        else
            log_info "已跳过AWS存储修复。人工入口: wget -O /tmp/thinkingai/storage_ready_for_existing_eks.sh ${AWS_TOOL_BASE_URL}/storage_ready_for_existing_eks.sh && bash /tmp/thinkingai/storage_ready_for_existing_eks.sh"
        fi
    fi

    [[ -n "$AWS_CONSOLIDATION_CANDIDATES" ]] || return 0
    if ! _aws_confirm_full_yes "是否将以上NodePool的consolidationPolicy改为WhenEmpty？完整输入 yes 确认: "; then
        log_info "未输入完整yes，NodePool驱逐策略保持不变"
        return 0
    fi
    for name in $AWS_CONSOLIDATION_CANDIDATES; do
        current=$(kubectl get nodepools.karpenter.sh "$name" -o jsonpath='{.spec.disruption.consolidationPolicy}' 2>/dev/null) || {
            log_error "NodePool ${name} 修复前重读失败，已跳过"
            ((failed += 1))
            continue
        }
        if [[ "$current" != "WhenEmptyOrUnderutilized" ]]; then
            log_warning "NodePool ${name} 当前策略已变为${current:-<unset>}，不再是候选，已跳过"
            continue
        fi
        if ! kubectl patch nodepools.karpenter.sh "$name" --type=merge -p '{"spec":{"disruption":{"consolidationPolicy":"WhenEmpty"}}}'; then
            log_error "NodePool ${name} consolidationPolicy patch失败"
            ((failed += 1))
            continue
        fi
        actual=$(kubectl get nodepools.karpenter.sh "$name" -o jsonpath='{.spec.disruption.consolidationPolicy}' 2>/dev/null) || actual=""
        if [[ "$actual" == "WhenEmpty" ]]; then
            log_success "NodePool ${name}: WhenEmptyOrUnderutilized -> WhenEmpty"
        else
            log_error "NodePool ${name} 修改后读回值异常: ${actual:-<unset>}"
            ((failed += 1))
        fi
    done
    [[ $failed -eq 0 ]]
}

print_common_preflight_plan() {
    echo -e "\n${BOLD}$(_banner_line "公共前置检查计划")${NC}"
    log_info "- kubectl检查"
    log_info "- K8S集群连通性检查"
    log_info "- Kyverno K8S兼容性检查"
    log_info "- K8S所属环境与服务模式检查"
    log_info "  (完成环境识别后，将按 Standard / Serverless / Hybrid 发布本次后续检查计划)"
}

print_standard_check_plan() {
    echo -e "\n${BOLD}$(_banner_line "Standard后续检查计划")${NC}"
    log_info "- 节点组业务规划选择"
    log_info "- 块存储StorageClass就绪检查(te-disk)"
    log_info "- 网络存储StorageClass就绪检查(te-nfs)"
    log_info "- Pod部署启动检查(并发探测所有节点池)"
    log_info "- 节点池与节点配置检查"
    log_info "- 节点组契约校验(规格/付费类型/污点 vs 池名声明)"
    log_info "- 本地服务器访问Pod网络连通性检查(兼容性验证)"
    log_info "- 本地服务器访问Kubernetes Service连通性检查(NodePort)"
    log_info "- Pod访问本地服务器网络连通性检查"
    log_info "- Pod访问数数公网仓库连通性检查(严格HTTPS)"
    log_info "- Pod访问集群内MySQL连通性检查"
    log_info "- Pod访问集群内云主机延迟检查(<${HOST_LATENCY_THRESHOLD_MS}ms)"
    log_info "- 端到端存储验证(te-disk RWO)"
    log_info "- 端到端存储验证(te-nfs RWX基础)"
    log_info "- 端到端存储验证(te-nfs RWX跨节点共享)"
    log_info "- 测试PV清理与检查结果总览"
}

print_serverless_check_plan() {
    echo -e "\n${BOLD}$(_banner_line "Serverless后续检查计划")${NC}"
    log_info "- 云平台Serverless特性检查"
    log_info "- 每个Serverless虚拟节点健康检查"
    log_info "- 指定Serverless虚拟节点Pod部署启动检查"
    log_info "- Pod访问数数公网仓库连通性检查(严格HTTPS)"
    log_info "- Pod访问ClusterIP Service检查"
    log_info "- Pod访问MySQL网络检查"
    log_info "- te-disk StorageClass与RWO端到端验证"
    log_info "- te-nfs StorageClass与RWX基础验证"
    log_info "- 同一Serverless虚拟节点双Pod RWX共享验证"
    log_info "- 跨Serverless虚拟节点RWX共享验证(至少两个健康虚拟节点)"
    log_info "- Serverless临时资源回收"
    log_info "- 检查结果总览"
    log_info "    (Serverless不检查NodePort、宿主机网络、物理节点容量或标准节点池契约)"
}

print_serverless_skip_plan() {
    echo -e "\n${BOLD}$(_banner_line "Serverless兼容入口分流计划")${NC}"
    log_info "- 当前集群无Serverless虚拟节点，登记SKIP"
    log_info "- 输出统一检查结果总览并正常结束"
    log_info "    (兼容入口仅执行Serverless分支，不执行Standard检查；完整检查请运行k8sAvailCheck.sh)"
}

print_mode_specific_plan() {
    case "$SERVERLESS_MODE" in
    Serverless) print_serverless_check_plan ;;
    Standard) print_standard_check_plan ;;
    Hybrid)
        print_serverless_check_plan
        print_standard_check_plan
        ;;
    esac
}

# ==================== 主执行流程 ====================
main() {
    local cli_mode="full"
    local target_node_selector=""
    if [[ ${1:-} == "--ack-te-nfs-check" ]]; then
        cli_mode="ack-te-nfs"
        shift
    elif [[ ${1:-} == "--node-selector" ]]; then
        cli_mode="target-node-selector"
        if [[ $# -lt 2 || -z ${2:-} ]]; then
            log_error "--node-selector必须提供逗号分隔的精确标签选择器"
            SCRIPT_COMPLETED=true
            return 2
        fi
        target_node_selector="$2"
        shift 2
    elif [[ ${1:-} == "--help" || ${1:-} == "-h" ]]; then
        cat <<'EOF_USAGE'
用法:
  bash k8sAvailCheck.sh                     # 完整K8S就绪性检查
  bash k8sAvailCheck.sh --ack-te-nfs-check  # 仅检查/修正ACK te-nfs并验证PVC目录隔离
  bash k8sAvailCheck.sh --node-selector 'node.k8s.te/nodepool-name=reserved-64c256g,kubernetes.io/arch=amd64'
                                            # 仅检查指定标签命中的目标节点池及真实调度能力
EOF_USAGE
        SCRIPT_COMPLETED=true
        return 0
    elif [[ $# -gt 0 ]]; then
        log_error "未知参数: $1"
        log_info "可用专项入口: --ack-te-nfs-check、--node-selector '<key=value,...>'"
        SCRIPT_COMPLETED=true
        return 2
    fi
    if [[ $# -gt 0 ]]; then
        log_error "专项入口不接受额外参数: $*"
        SCRIPT_COMPLETED=true
        return 2
    fi

    echo -e "${BOLD}$(_banner_rule)"
    log_info "K8S 就绪可用性确保脚本 v3.0"
    log_info "开始时间: $(date '+%Y-%m-%d %H:%M:%S')"
    log_info "日志文件: $LOG_FILE"
    log_info "测试物料/异常详情目录: $ARTIFACT_DIR (测试 yaml 与异常 describe 落盘于此, 资源回收后仍可凭此 kubectl apply -f 复现)"
    echo -e "$(_banner_rule)${NC}"

    echo -e "\n${BOLD}$(_banner_line "检查项说明")${NC}"
    log_info "本脚本先完成公共前置检查，再根据云平台和服务模式发布对应检查计划。"
    log_info "- Standard集群：节点池与调度能力、NodePort Service、宿主机网络及标准存储验证"
    log_info "- Serverless：虚拟节点、ClusterIP Service 及Serverless存储验证"
    log_info "- Hybrid：分别执行Serverless与Standard检查，统一汇总且互不遮蔽失败"
    log_info "- 存储动态供给、挂载与读写：按模式验证te-disk(RWO)和te-nfs(RWX)"
    log_info "- Pod、Service/NodePort 与云主机网络连通性：NodePort和宿主机项仅适用于Standard分支"
    log_info "- Pod访问数数公网仓库连通性：所有Pod调度域严格通过HTTPS访问两个数数仓库，不回退HTTP"
    log_info "执行期间会在 namespace=debug 创建临时探测资源（Deployment、Service、PVC、Pod），结束后自动清理；测试yaml与诊断信息保留在物料目录。"

    print_common_preflight_plan
    echo ""

    checkUser
    install_kubectl
    record_result "kubectl检查" "PASS" "kubectl已就绪(版本匹配目标${K8S_VERSION})"
    test_k8s_connection
    record_result "K8S集群连通性检查" "PASS" "集群连接正常"

    if [[ "$cli_mode" == "target-node-selector" ]]; then
        cloud_platform=$(detect_cloud_platform)
        record_result "K8S所属环境检查" "PASS" "云平台=${cloud_platform}；进入指定节点标签专项检查"
        ensure_namespace
        local target_check_rc=0
        if run_target_node_selector_check "$target_node_selector"; then
            record_result "指定节点标签专项检查" "PASS" "全部命中节点就绪，且业务镜像Pod已真实调度成功"
        else
            target_check_rc=1
            record_result "指定节点标签专项检查" "FAIL" "标签未命中、节点未就绪或真实调度验证失败，详见日志与物料"
        fi
        print_summary
        log_info "指定节点标签专项检查结束；未执行Kyverno、Serverless/Hybrid分流、节点组规划、其他节点池、存储、网络、MySQL或历史PV清理"
        SCRIPT_COMPLETED=true
        return "$target_check_rc"
    fi

    if [[ "$cli_mode" == "ack-te-nfs" ]]; then
        cloud_platform=$(detect_cloud_platform)
        if [[ "$cloud_platform" != *alibaba* && "$cloud_platform" != *ali* ]]; then
            record_result "ACK te-nfs专项入口" "FAIL" "当前云平台=${cloud_platform}，该入口仅允许阿里云ACK"
            print_summary
            SCRIPT_COMPLETED=true
            return 1
        fi
        record_result "K8S所属环境检查" "PASS" "云平台=${cloud_platform}；进入ACK te-nfs专项检查"
        ensure_namespace
        if ensure_nfs_storageclass "$cloud_platform"; then
            record_result "网络存储SC就绪检查(te-nfs)" "PASS" "ACK te-nfs volumeAs=subpath并已回读确认"
            if verify_ack_te_nfs_pvc_isolation; then
                record_result "ACK te-nfs双PVC目录隔离验证" "PASS" "PVC-A/PVC-B绑定不同PV且文件双向不可见"
            else
                record_result "ACK te-nfs双PVC目录隔离验证" "FAIL" "两个PVC目录未证明隔离或测试资源回收失败，详见日志与物料"
            fi
        else
            record_result "ACK te-nfs双PVC目录隔离验证" "SKIP" "te-nfs SC配置未就绪，未创建测试PVC"
        fi
        print_summary
        log_info "ACK te-nfs专项检查结束；未执行Kyverno、节点/节点组、网络、MySQL或te-disk检查"
        SCRIPT_COMPLETED=true
        return 0
    fi

    ensure_namespace
    check_kyverno_compatibility

    cloud_platform=$(detect_cloud_platform)

    if ! detect_serverless_mode "$cloud_platform"; then
        record_result "K8S所属环境检查" "FAIL" "云平台=${cloud_platform}；无法安全识别Serverless/Standard/Hybrid"
        print_summary
        SCRIPT_COMPLETED=true
        return 1
    fi
    record_result "K8S所属环境检查" "PASS" "云平台=${cloud_platform}；服务模式=${SERVERLESS_MODE}"

    case "$K8S_CHECK_SCOPE" in
    auto | serverless) ;;
    *)
        record_result "检查范围参数" "FAIL" "K8S_CHECK_SCOPE仅支持auto或serverless，当前=${K8S_CHECK_SCOPE}"
        print_summary
        SCRIPT_COMPLETED=true
        return 1
        ;;
    esac

    # AWS EKS 的操作类型会决定本轮是先创建/补充业务节点池，还是直接执行现有
    # NodePool及EKS可用性检查。应在环境识别完成后立即确认，再发布后续计划；
    # 这样计划和后续执行都建立在管理员已经选定的本轮目标之上。
    # 显式Serverless兼容入口保持原有隔离，不进入AWS NodePool操作流程。
    if [[ "$K8S_CHECK_SCOPE" == "auto" && "$cloud_platform" == *aws* ]]; then
        if ! check_aws_nodepool_gate; then
            print_summary
            log_error "AWS EKS NodePool操作入口未通过，本轮停止"
            SCRIPT_COMPLETED=true
            return 1
        fi
    fi

    if [[ "$K8S_CHECK_SCOPE" == "serverless" && "$SERVERLESS_MODE" == "Standard" ]]; then
        print_serverless_skip_plan
    elif [[ "$K8S_CHECK_SCOPE" == "serverless" ]]; then
        print_serverless_check_plan
    else
        print_mode_specific_plan
    fi

    if [[ "$K8S_CHECK_SCOPE" == "serverless" ]]; then
        if [[ "$SERVERLESS_MODE" == "Standard" ]]; then
            record_result "Serverless/检查分流" "SKIP" "当前为Standard模式，无Serverless虚拟节点可检查"
        else
            run_serverless_checks_inline
        fi
        finalize_availability_check "Serverless"
        log_info "K8S Serverless可用性检查结束  $(date '+%Y-%m-%d %H:%M:%S')"
        SCRIPT_COMPLETED=true
        return 0
    fi

    if [[ "$SERVERLESS_MODE" == "Serverless" ]]; then
        run_serverless_checks_inline
        finalize_availability_check "Serverless"
        log_info "K8S Serverless可用性检查结束  $(date '+%Y-%m-%d %H:%M:%S')"
        SCRIPT_COMPLETED=true
        return 0
    elif [[ "$SERVERLESS_MODE" == "Hybrid" ]]; then
        run_serverless_checks_inline
    fi

    select_nodepool_business_plan "$cloud_platform"

    # 内置K8S(自建, 节点名含 te-k8s): 自动为节点补打 billing-mode=reserved, 统一各平台语义。
    # 须在 ensure_storageclass / pod_deploy_check 之前, 以便下游节点池归类/契约校验看到该标签。
    label_internal_k8s_nodes "$cloud_platform"

    # CSI 不再做组件级预检查(SC.provisioner 与 CSIDriver 对象解耦, grep 期望组件只增误报);
    # CSI 就绪由末尾 verify_storage_e2e 端到端真实建 PVC + 起挂载 Pod 作唯一金标准。
    local disk_ready=0
    ensure_storageclass "$cloud_platform"
    storageclass_rc=$?
    if [[ $storageclass_rc -eq 0 ]]; then
        disk_ready=1
        record_result "块存储StorageClass就绪检查" "PASS" "默认StorageClass(te-disk)就绪"
    elif [[ $storageclass_rc -eq 2 ]]; then
        if [[ "$cloud_platform" == *huawei* && (-n "$HUAWEI_TE_DISK_PVCS" || -n "$HUAWEI_TE_DISK_PVS") ]]; then
            disk_ready=1
            record_result "块存储StorageClass就绪检查" "PASS" "旧SC仍被业务PVC/PV使用，因此不会更新为GPSSD2；已绑定卷和现有Pod不受影响"
        else
            record_result "块存储StorageClass就绪检查" "SKIP" "管理员未授权初始化te-disk；已保持原StorageClass不变"
        fi
    else
        record_result "块存储StorageClass就绪检查" "FAIL" "默认StorageClass未就绪，请确认CSI插件与手动配置指引"
    fi

    # 网络存储SC(te-nfs)就绪检查: 客户控制台建(阿里/腾讯/火山)只确认存在, 脚本侧建(内置K8S/华为/AWS)按平台处置。
    # nfs_ready=1 表示 te-nfs 已存在可进网络存储端到端验证; 0 表示未就绪(打印了模版/TODO), 跳过网络 e2e。
    # 须在 AWS 提前 return 之前调用, 以便 AWS 也能打印 te-nfs 模版。
    local nfs_ready=1
    if ensure_nfs_storageclass "$cloud_platform"; then
        case "$HUAWEI_TE_NFS_OUTCOME" in
        reused) record_result "网络存储SC就绪检查(te-nfs)" "WARN" "沿用非推荐te-nfs；配置差异已披露，继续端到端验证" ;;
        fallback) record_result "网络存储SC就绪检查(te-nfs)" "WARN" "推荐SC初始化未完成但同名te-nfs仍存在；继续端到端验证" ;;
        rebuilt) record_result "网络存储SC就绪检查(te-nfs)" "PASS" "已重新初始化为华为CCE推荐te-nfs" ;;
        *) record_result "网络存储SC就绪检查(te-nfs)" "PASS" "网络存储StorageClass(te-nfs)已就绪" ;;
        esac
    else
        nfs_ready=0
        # FAIL 已由 ensure_nfs_storageclass 内部按平台登记, 此处不重复登记
    fi

    # 平台专属附加项: 腾讯 imc-operator；AWS仅执行只读CSI与NodePool策略审计。
    case $cloud_platform in
    *tencent*) check_tencent_cloud_features ;;
    *aws*) check_aws_cloud_features ;;
    esac

    # Pod部署启动检查: 按平台节点池映射并发探测各池可调度性(弹性池触发 autoscaler 0->1)。
    # 全程不阻断: 未通过的节点池红色标注原因, 就绪节点池继续后续检查。结果由函数内部登记。
    pod_deploy_check "$cloud_platform"

    # 节点池探测结束后只读取一次Nodes列表。池内一致性与契约校验必须复用同一快照，
    # 避免超大集群把逐节点查询放大为数百次Kubernetes API调用。
    local node_snapshot_ready=0
    if refresh_node_snapshot; then
        node_snapshot_ready=1
    else
        record_result "节点池与节点配置检查(池内一致性)" "FAIL" "Nodes API快照读取失败，未基于不完整数据继续"
        record_result "节点组契约校验(规格/付费类型/污点)" "FAIL" "Nodes API快照读取失败，契约校验未执行"
    fi

    # 节点池和节点配置检查: 弹性池节点此时已拉起可见，全部读取本轮快照。
    if [[ $node_snapshot_ready -eq 1 ]] && discover_and_check_nodes "$cloud_platform"; then
        record_result "节点池与节点配置检查(池内一致性)" "PASS" "节点池归类与规格/标签/污点一致性通过；Nodes API读取1次"
    elif [[ $node_snapshot_ready -eq 1 ]]; then
        record_result "节点池与节点配置检查(池内一致性)" "WARN" "部分节点池内存在规格/标签/污点不一致，详见日志；Nodes API读取1次"
    else
        log_error "节点快照不可用，跳过节点池一致性明细，避免重复请求或使用不同时间点数据"
    fi

    # 节点组契约校验: 池实际规格/付费类型/污点 vs 池名声明。全程不阻断, 结果由函数内部登记。
    [[ $node_snapshot_ready -eq 1 ]] && check_nodepool_contract "$cloud_platform"

    # 对每个就绪节点池的 Pod 做双向网络连通性测试, 完成后清理探测资源。结果由函数内部登记。
    run_network_checks_per_pool

    # 块存储验证固定针对 te-disk，不依赖其他默认 StorageClass。
    if [[ $disk_ready -ne 1 ]]; then
        record_result "端到端存储验证(块存储 te-disk, RWO)" "SKIP" "te-disk StorageClass未就绪，未创建必然失败的测试PVC"
    elif verify_storage_e2e "te-disk" "块存储 te-disk RWO" "te-csi-check-disk" "ReadWriteOnce"; then
        record_result "端到端存储验证(块存储 te-disk, RWO)" "PASS" "RWO PVC动态供给、挂载与单Pod读写成功"
    elif [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
        record_result "端到端存储验证(块存储 te-disk, RWO)" "FAIL" "镜像拉取失败，存储端到端未完成验证；请先检查节点到镜像仓库的网络、DNS、认证或镜像缓存"
    else
        record_result "端到端存储验证(块存储 te-disk, RWO)" "FAIL" "te-disk 缺失或RWO PVC未Bound、挂载或读写失败，请排查块存储CSI"
        [[ "$cloud_platform" == *aws* ]] && _aws_mark_storage_repair_needed "te-disk端到端验证失败"
    fi

    # ACK重建SC后补充双PVC隔离验证；已有合规SC在专项入口也会执行该验证。
    if [[ $nfs_ready -eq 1 && "$cloud_platform" == *alibaba* && "$ACK_TE_NFS_REBUILT" == true ]]; then
        if verify_ack_te_nfs_pvc_isolation; then
            record_result "ACK te-nfs双PVC目录隔离验证" "PASS" "重建后两个PVC绑定不同PV且文件双向不可见"
        else
            record_result "ACK te-nfs双PVC目录隔离验证" "FAIL" "重建后未证明PVC目录隔离或测试资源回收失败，详见日志与物料"
        fi
    fi

    # 文件存储 te-nfs: RWX 基础读写 + 条件性的跨节点共享读写验证。
    if [[ $nfs_ready -eq 1 ]]; then
        local nfs_hint=""
        case $cloud_platform in
        *huawei*)
            if [[ "$HUAWEI_TE_NFS_OUTCOME" == reused || "$HUAWEI_TE_NFS_OUTCOME" == fallback ]]; then
                nfs_hint="当前沿用非推荐te-nfs，请结合实际nfs-provisioner/NFS服务端排查动态供给、网络和挂载权限"
            else
                nfs_hint="华为CCE Everest te-nfs 依赖 VPCEP(VPC 终端节点)配置，若失败请先确认 VPCEP 是否已正确配置"
            fi
            ;;
        esac
        if verify_storage_e2e "te-nfs" "文件存储 te-nfs RWX基础" "te-csi-check-nfs" "ReadWriteMany" "$nfs_hint"; then
            record_result "端到端存储验证(文件存储 te-nfs, RWX基础)" "PASS" "RWX PVC动态供给、挂载与单Pod读写成功"
            local schedulable_nodes
            schedulable_nodes=$(count_ready_standard_nodes)
            if [[ "$schedulable_nodes" -lt 2 ]]; then
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "SKIP" "仅${schedulable_nodes}个可调度节点，无法验证跨节点共享；RWX基础读写已通过"
            elif verify_nfs_rwx_cross_node "te-nfs" "te-csi-check-nfs-rwx" "$nfs_hint"; then
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "PASS" "Writer/Reader位于不同节点，跨节点共享读写成功"
            elif [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "FAIL" "镜像拉取失败，存储端到端未完成验证；请先检查节点到镜像仓库的网络、DNS、认证或镜像缓存${nfs_hint:+(${nfs_hint})}"
            else
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "FAIL" "跨节点RWX挂载或共享读写失败，请查看测试物料与describe${nfs_hint:+(${nfs_hint})}"
            fi
        else
            if [[ "$STORAGE_WAIT_REASON" == "image-pull-failed" ]]; then
                record_result "端到端存储验证(文件存储 te-nfs, RWX基础)" "FAIL" "镜像拉取失败，存储端到端未完成验证；请先检查节点到镜像仓库的网络、DNS、认证或镜像缓存${nfs_hint:+(${nfs_hint})}"
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "SKIP" "镜像拉取失败，RWX基础存储未完成验证，跳过跨节点共享验证"
            else
                record_result "端到端存储验证(文件存储 te-nfs, RWX基础)" "FAIL" "RWX PVC未Bound、挂载或单Pod读写失败，请排查文件存储CSI${nfs_hint:+(${nfs_hint})}"
                record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "SKIP" "RWX基础验证未通过，跳过跨节点共享验证"
                [[ "$cloud_platform" == *aws* ]] && _aws_mark_storage_repair_needed "te-nfs端到端验证失败"
            fi
        fi
    else
        record_result "端到端存储验证(文件存储 te-nfs, RWX基础)" "SKIP" "te-nfs 未就绪(见网络存储SC就绪检查)，跳过RWX验证"
        record_result "端到端存储验证(文件存储 te-nfs, RWX跨节点共享)" "SKIP" "te-nfs 未就绪，跳过跨节点共享验证"
    fi

    finalize_availability_check "$SERVERLESS_MODE"
    [[ "$cloud_platform" == *aws* ]] && run_aws_postcheck_actions

    log_info "K8S可用性检查结束  $(date '+%Y-%m-%d %H:%M:%S')"
    log_info "如有异常信息提示请跟进确认处理！完整日志已保存至: $LOG_FILE"
    if [[ -d "$ARTIFACT_DIR" ]]; then
        log_info "测试物料与异常详情(yaml/describe)已保存至: $ARTIFACT_DIR，可用 kubectl apply -f 复现并排查"
    fi
    SCRIPT_COMPLETED=true
}

# ==================== 资源清理(异常退出兜底) ====================
# EXIT trap: 脚本未正常完成时清理可能残留的测试资源，避免nginx-test/np-probe-*遗留计费节点
cleanup_on_exit() {
    if ! $SCRIPT_COMPLETED; then
        if [[ -n "${TARGET_NODE_SELECTOR_PROBE_POD:-}" ]]; then
            target_node_selector_cleanup_probe "$TARGET_NODE_SELECTOR_PROBE_POD" ||
                log_error "异常退出时指定节点标签专项探测Pod未完成回收: ${NAMESPACE}/${TARGET_NODE_SELECTOR_PROBE_POD}"
        fi
        # Serverless异常退出同样按本轮run-id执行安全PV/PVC回收，避免误删并发检查或遗留计费卷。
        cleanup_serverless_resources false || log_error "异常退出时部分Serverless临时资源未完成回收，请按probe-run=${PROBE_RUN_LABEL}复核"
        # 兼容旧测试资源(nginx-test)与新探测资源(np-probe-*),按label批量清理
        if kubectl get deployment -n "$NAMESPACE" -l app=nginx-test 2>/dev/null | grep -q . ||
            kubectl get deployment -n "$NAMESPACE" -l app="${PROBE_PREFIX}" 2>/dev/null | grep -q . ||
            kubectl get service -n "$NAMESPACE" -l app="${PROBE_PREFIX}" 2>/dev/null | grep -q .; then
            log_warning "检测到脚本异常退出，清理残留测试资源(nginx-test/${PROBE_PREFIX}-*)，避免弹性池遗留计费节点..."
            kubectl delete deployment -n "$NAMESPACE" -l app=nginx-test --force --grace-period=0 &>/dev/null
            kubectl delete deployment -n "$NAMESPACE" -l app="${PROBE_PREFIX}" --force --grace-period=0 &>/dev/null
            kubectl delete pods -n "$NAMESPACE" -l app=nginx-test --force --grace-period=0 &>/dev/null
            kubectl delete pods -n "$NAMESPACE" -l app="${PROBE_PREFIX}" --force --grace-period=0 &>/dev/null
            kubectl delete service -n "$NAMESPACE" -l app="${PROBE_PREFIX}" --ignore-not-found &>/dev/null
        fi
        # 端到端存储验证残留(te-csi-check Pod/PVC): PVC 残留会持续占用并计费底层云盘, 务必清理
        if kubectl get pvc -n "$NAMESPACE" -l app=te-csi-check 2>/dev/null | grep -q . ||
            kubectl get pod -n "$NAMESPACE" -l app=te-csi-check 2>/dev/null | grep -q .; then
            log_warning "检测到脚本异常退出，清理端到端存储验证残留(te-csi-check Pod/PVC)，避免遗留计费云盘..."
            kubectl delete pod -n "$NAMESPACE" -l app=te-csi-check --force --grace-period=0 &>/dev/null
            kubectl delete pvc -n "$NAMESPACE" -l app=te-csi-check --ignore-not-found &>/dev/null
        fi
    fi
}

trap 'log_error "脚本执行中断"; exit 1' INT TERM
trap cleanup_on_exit EXIT

main "$@"
