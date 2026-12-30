# NVSentinel (DCE GPU 故障防护封装版)

NVSentinel 是 NVIDIA 开源的 Kubernetes 原生 GPU 集群健康检测与自动化故障处置平台，覆盖**检测（Detect）→ 隔离（Quarantine）→ 排空（Drain）→ 修复与验证（Remediate & Validate）**完整闭环。

本 Helm Chart 基于上游 **NVSentinel `v1.31.0`** 按 DCE 规范二次封装，主要适配包括：

- **四档渐进式处置模型**：通过 `nvsentinel.global.actionScope` 一键控制启用范围，默认保守开启「仅检测告警（`detect-only`）」。
- **Kpanda 图形表单精简 Schema**：[values.schema.json](./values.schema.json) 暴露 22 个核心业务配置项并支持条件显隐联动；底层基础配置保留在 `values.yaml` 中供 YAML 视图调整。
- **渲染期防错拦截**：在 Helm 模板阶段提前拦截会导致 Pod CrashLoop 或误杀业务的跨字段配置冲突。
- **DCE 开箱即用与离线支持**：内置 `gpu-health-recorder`（`0.1.0-rc.3`，默认关闭、按需开启，开启后自动继承内置/外部 MongoDB 连接与证书配置），默认适配宿主机 NVIDIA 驱动、Percona MongoDB 单副本、通用裸金属重启提供器，并内置 `.relok8s-images.yaml`（46 条镜像规则）与 `*.m.daocloud.io` 镜像代理。

---

## 前置条件与环境依赖

| 依赖项 | 是否必需 | 说明 |
|---|---|---|
| **Kubernetes** | 必需 | 建议 `v1.26+`（已验证至 `v1.32`），Helm `v3.14+` |
| **cert-manager** | 必需（内置 MongoDB 时） | 内置 Percona MongoDB（PSMDB）依赖 `cert-manager` 签发集群内 mTLS 证书；未安装会导致证书资源创建失败 |
| **默认 StorageClass** | 必需（内置 MongoDB 时） | 内置 MongoDB 单副本默认申请 `8Gi`（`ReadWriteOnce`）持久化卷（PVC） |
| **NVIDIA GPU 驱动与设备插件** | 必需（GPU 节点） | GPU 节点需带有 `nvidia.com/gpu.present=true` 标签；`metadata-collector` 默认使用 `runtimeClassName: nvidia`（DRA 集群需改设 `nvsentinel.global.gpuDraEnabled: true`） |
| **NVIDIA DCGM** | 必需（开启 GPU 检测时） | 默认 `operator-service` 模式，按序连接 `nvidia-dcgm-dra.gpu-operator.svc:5555` 或 `nvidia-dcgm.gpu-operator.svc:5555` |
| **Prometheus Operator** | 可选 | `PodMonitor` 默认开启（`nvsentinel.podMonitor.enabled: true`），若集群未安装 `monitoring.coreos.com/v1` CRD 请在 YAML 中设为 `false` |
| **IB / RoCE 网卡** | 可选 | 仅开启 `nicHealthMonitor` 时需要节点具备 InfiniBand / RoCE 硬件环境 |

> **宿主机驱动 vs GPU Operator 驱动容器**：
> 本 Chart 默认设置 `nvsentinel.labeler.assumeDriverInstalled: true` 及 `nvsentinel.janitor.config.controllers.gpuReset.resetJob.hostDriverRootPath: "/"`（适配 DCE 宿主机直接安装 NVIDIA 驱动的场景）。如果你的集群是通过 **GPU Operator 驱动容器**安装驱动，请在 YAML 中将前者改为 `false`，后者改回 `"/run/nvidia/driver"`。

---

## 四档处置范围（Automation Scope）

通过 `nvsentinel.global.actionScope` 控制自动化处置深度，Helm 会按当前档位自动部署或移除对应组件：

| 档位取值 | 表单名称 | 自动部署的组件 | 平台行为 |
|---|---|---|---|
| `detect-only`（默认） | Detect & Alert Only | 检测组件 + `platform-connectors` + `labeler` + `metadata-collector` + `mongodb-store`（可选开启 `gpu-health-recorder`） | 仅检测、记录故障并更新 Node Condition，不干预调度和业务 |
| `quarantine` | Detect + Quarantine | 以上 + `fault-quarantine` | 对符合策略的致命故障自动隔离（`cordon`）节点，停止调度新任务 |
| `drain` | Detect + Quarantine + Drain | 以上 + `node-drainer` | 隔离后按排空策略处理节点上的 Pod |
| `remediate` | Full Automation (Remediation) | 以上 + `fault-remediation` + `janitor` + `janitor-provider`（开启验证时额外加 `lifecycle-manager`） | 排空后自动执行单卡重置（`GPUReset`）或整机重启（`RebootNode`），可选修复后 DCGM 诊断 |

> **注意**：
> - 调低 `actionScope` 档位后，**正在处置中或已被隔离的节点不会自动解除隔离（uncordon）**，需运维人工确认处理。
> - 当 `global.actionScope` 非空时，上述 6 个组件的启停完全由 `actionScope` 接管（忽略上游旧的 `global.faultQuarantine.enabled` 等开关）；当 `global.actionScope` 置空时自动回退上游原生开关行为。

---

## 表单配置项（Schema 全部 22 个字段）

下表列出 Kpanda 图形表单暴露的全部 22 个字段（所有路径均位于顶层 `nvsentinel.` 下）。

### 1. 核心设置（Core Protection Settings）

| Values 路径 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `nvsentinel.global.actionScope` | `detect-only` \| `quarantine` \| `drain` \| `remediate` | `detect-only` | 自动化处置总闸门，控制下游组件启停及表单分组显隐 |
| `nvsentinel.global.gpuHealthMonitor.enabled` | `boolean` | `true` | 开启 GPU 健康检测（DCGM ECC、PCIe、NVLink 等） |
| `nvsentinel.global.syslogHealthMonitor.enabled` | `boolean` | `true` | 开启系统内核日志检测（XID、SXID、GPU 掉卡） |
| `nvsentinel.global.nicHealthMonitor.enabled` | `boolean` | `false` | 开启 IB / RoCE 网卡端口与链路健康检测 |
| `nvsentinel.global.kubernetesObjectMonitor.enabled` | `boolean` | `false` | 开启 K8s 对象监控（节点持续 `NotReady > 2h`；物理机需人工替换） |
| `nvsentinel.global.remediationMode` | `single-gpu` \| `node-reboot` | `single-gpu` | 仅 `remediate` 显示。`single-gpu` 优先单卡重置（`GPUReset` + 部分排空）；`node-reboot` 统一整机重启（`RebootNode`） |
| `nvsentinel.global.postRemediationValidation.enabled` | `boolean` | `false` | 仅 `remediate` 显示。开启后自动部署 `lifecycle-manager` 并在整机重启后执行 `dcgmi diag`，通过后才恢复调度 |

### 2. 检测细项（GPU Thermal / Syslog / Event Deduplication）

| Values 路径 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `nvsentinel.gpu-health-monitor.dcgmFieldsMonitoring.gpuTempLimitMonitoringEnabled` | `boolean` | `true` | 仅开启 GPU 检测时显示。开启 GPU 过热余量监控 |
| `nvsentinel.gpu-health-monitor.dcgmFieldsMonitoring.gpuTempLimitStoreOnly` | `boolean` | `true` | 仅开启过热监控时显示。设为 `true` 时过热只记录告警，不作为致命故障触发隔离 |
| `nvsentinel.syslog-health-monitor.enabledChecks` | `string[]`（`SysLogsXIDError`, `SysLogsSXIDError`, `SysLogsGPUFallenOff`, `SysLogsNICDriverError`） | 前 3 项 | 仅开启 Syslog 检测时显示。开启状态下至少保留 1 项 |
| `nvsentinel.platformConnector.dedup.enabled` | `boolean` | `false` | 重复事件抑制（仅作用于 Syslog XID/SXID）：3 分钟内重复故障仍记录，但不重复触发自动处置 |

### 3. 隔离与熔断（Quarantine & Circuit Breaker，非 `detect-only` 显示）

| Values 路径 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `nvsentinel.fault-quarantine.builtinRuleToggles.gpu` | `auto` \| `warn` | `warn` | GPU 致命故障隔离策略（`auto` 自动隔离 / `warn` 只告警）；仅开启 GPU 检测时显示 |
| `nvsentinel.fault-quarantine.builtinRuleToggles.syslog` | `auto` \| `warn` | `warn` | Syslog 致命故障隔离策略；仅开启 Syslog 检测时显示 |
| `nvsentinel.fault-quarantine.builtinRuleToggles.nic` | `auto` \| `warn` | `auto` | 网卡致命故障隔离策略；仅开启 NIC 检测时显示 |
| `nvsentinel.fault-quarantine.builtinRuleToggles.k8sObject` | `auto` \| `warn` | `auto` | K8s 节点 NotReady 致命故障隔离策略；仅开启 K8s 检测时显示 |
| `nvsentinel.fault-quarantine.circuitBreaker.enabled` | `boolean` | `true` | 自动处置熔断开关。任一阈值触发即暂停自动隔离与自动解除隔离，需人工复位 |
| `nvsentinel.fault-quarantine.circuitBreaker.maxCordonedNodes` | `integer >= 0` | `0` | 存量上限：集群同时处于 NVSentinel 隔离态的节点数上限（`0` 表示不限） |
| `nvsentinel.fault-quarantine.circuitBreaker.percentage` | `integer [0, 100]` | `50` | 速率上限：5 分钟内新增隔离占 GPU 节点总数的比例上限（向上取整，`0` 表示不限） |

### 4. 排空（Node Draining，`drain` / `remediate` 显示）

| Values 路径 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `nvsentinel.node-drainer.defaultDrainMode` | `AllowCompletion` \| `Immediate` \| `DeleteAfterTimeout` | `AllowCompletion` | 默认 Pod 处理方式：等待结束 / 立即驱逐 / 超时强删 |
| `nvsentinel.node-drainer.deleteAfterTimeoutMinutes` | `integer >= 1` | `60` | 仅 `DeleteAfterTimeout` 显示。从故障事件创建时间起计时的超时分钟数 |
| `nvsentinel.node-drainer.drainGPUPods` | `boolean` | `false` | 仅驱逐使用 GPU 的 Pod，保留纯 CPU Pod（注意：整机重启时 CPU Pod 仍会中断） |

### 5. 修复限制（Remediation Limits，仅 `remediate` 显示）

| Values 路径 | 类型 / 可选值 | 默认值 | 说明 |
|---|---|---|---|
| `nvsentinel.fault-remediation.maxRemediationAttempts` | `integer >= 0` | `2` | 节点恢复前同类修复动作的最大累计尝试次数（含首次）；超限后转人工处理，`0` 表示不限 |

---

## 常用非表单配置（YAML 视图）

以下基础部署参数不在图形表单展示，但已在 `values.yaml` 中保留默认值，可直接在 YAML 视图或通过 `--set` / `-f` 修改：

| Values 路径 | 默认值 | 使用场景 |
|---|---|---|
| `nvsentinel.global.gpuHealthRecorder.enabled` | `false` | 是否随 NVSentinel 一同部署内置的 `gpu-health-recorder` 服务（默认关闭，按需开启） |
| `nvsentinel.labeler.assumeDriverInstalled` | `true` | 宿主机装驱动保持 `true`；使用 GPU Operator 驱动容器时改为 `false` |
| `nvsentinel.janitor.config.controllers.gpuReset.resetJob.hostDriverRootPath` | `"/"` | 单卡 GPU 重置的宿主机驱动根路径；宿主机装驱动保持 `"/"`，GPU Operator 驱动容器改为 `"/run/nvidia/driver"` |
| `nvsentinel.janitor.config.controllers.gpuReset.resetJob.runtimeClassName` | `"nvidia"` | 启用 `global.gpuDraEnabled: true`（DRA 模式）或节点无 `nvidia` RuntimeClass 时需设为 `""` |
| `nvsentinel.mongodb-store.psmdb-db.replsets.rs0.size` | `1` | 生产高可用建议改为 `3`（需 ≥3 节点，同步可设 `unsafeFlags.replsetSize: false`） |
| `nvsentinel.mongodb-store.psmdb-db.replsets.rs0.volumeSpec.pvc.storageClassName` | 集群默认 SC | 指定 MongoDB 使用的 StorageClass |
| `nvsentinel.global.dcgm.mode` / `service.endpoint` | `operator-service` | 自定义 DCGM 接入方式（`operator-service` / `external-hostengine` / `embedded-mode`） |
| `nvsentinel.global.imagePullSecrets` | `[]` | 私有镜像仓库拉取凭据 |
| `nvsentinel.global.systemNodeSelector` / `systemNodeTolerations` | `{}` / `[]` | 将控制面 Deployment 调度至指定管控节点 |
| `nvsentinel.janitor-provider.csp.provider` | `generic` | 节点重启提供器（通用/裸金属环境默认 `generic`） |
| `nvsentinel.podMonitor.enabled` | `true` | 无 Prometheus Operator CRD 时设为 `false` |

> 任何未写在外层 `values.yaml` 中的子 Chart 高级参数（如 `resources`、自定义 `ruleSets`、`podDrainPolicies`、外部 PostgreSQL / MongoDB 配置等），均可按 Helm 原生路径 `nvsentinel.<子Chart名>.<字段>` 直接写在 YAML 中生效。

---

## 内置联动与渲染期安全校验

为防止前端通用表单无法拦截的跨字段误配导致 Pod CrashLoop 或误杀业务，模板层内置了以下保障机制：

### 自动联动规则
- **单卡优先（`remediate` + `single-gpu`）**：自动将 `fault-remediation` 的 `COMPONENT_RESET` 映射为 `GPUReset`、注入 `gpureset-template.yaml` 并补充 `gpuresets` RBAC，同时同步开启 `node-drainer` 与 `fault-quarantine.validation` 的 `partialDrainEnabled: true`。
- **整机重启 + 修复后验证（`remediate` + `node-reboot` + `postRemediationValidation.enabled: true`）**：自动开启 `lifecycle-manager` 与 `fault-quarantine` `[validation]` 配置段及 `validationrequests` RBAC，并将内置 `Post-reboot validation` 规则从 `[15, 24]` 扩展为 `[2, 15, 24]`，确保 `COMPONENT_RESET` 触发整机重启后同样执行 `dcgm-diag-test`。
- **内置隔离规则开关（`builtinRuleToggles`）**：仅精确控制 4 条内置规则的 `enabled`，不改动其他内置规则及用户自定义规则。

### 渲染期 `fail` 拦截规则（共 7 条）
1. **至少启用 1 个检测源**：`gpuHealthMonitor` / `syslogHealthMonitor` / `nicHealthMonitor` / `kubernetesObjectMonitor` 不可全关。
2. **Syslog 检测项不可为空**：开启 `syslogHealthMonitor` 时 `enabledChecks` 至少保留 1 项（防止 `syslog-health-monitor` 启动报错退出）。
3. **熔断阈值不可全为 0**：开启 `fault-quarantine` 且 `circuitBreaker.enabled: true` 时，`percentage`、`maxNodes`、`maxCordonedNodes`、`maxCordonedPercentage` 至少有 1 项 `> 0`（防止 `fault-quarantine` 启动报错退出）。
4. **枚举值强校验**：校验 `actionScope`、`remediationMode`、`defaultDrainMode`、`builtinRuleToggles.*` 取值合法性。
5. **禁止 `node-reboot` 混用部分排空**：`remediationMode: node-reboot` 且 `COMPONENT_RESET` 映射为 `RebootNode` 时，拦截显式开启 `partialDrainEnabled: true`，防止重启时误中断未驱逐的其他 GPU Pod。
6. **禁止排空策略全空**：开启 `node-drainer` 时，必须配置非空 `userNamespaces`、非空 `podDrainPolicies` 或 `nodeSelector` 为空的全集群 `customDrain`。
7. **拦截通配排空模式冲突**：当 YAML 中仅配置了单条 `name: "*"` 的 `userNamespaces` 且其 `mode` 与 `defaultDrainMode` 冲突时直接报错，防止静默覆盖。

---

## 快速安装与升级

### 方式一：Kpanda 控制台安装（推荐）
1. 进入目标集群 **Helm 模板**，选择对应仓库中的 **`nvsentinel`**。
2. 首次部署建议保持默认 **`Detect & Alert Only`** 观察一段时间，确认无误报后再通过「更新」逐步升级到 `Detect + Quarantine` → `Drain` → `Full Automation`。

### 方式二：Helm CLI 安装
```bash
# 1. 默认模式安装（仅检测告警）
helm upgrade --install nvsentinel <repo>/nvsentinel \
  --namespace nvsentinel --create-namespace \
  --version 1.31.0-rc.1

# 2. 升级到自动隔离（同时开启 GPU 致命故障自动隔离）
helm upgrade nvsentinel <repo>/nvsentinel \
  --namespace nvsentinel \
  --version 1.31.0-rc.1 \
  --reuse-values \
  --set nvsentinel.global.actionScope=quarantine \
  --set nvsentinel.fault-quarantine.builtinRuleToggles.gpu=auto

# 3. 卸载
helm uninstall nvsentinel -n nvsentinel
```

---

## 日常运维速查

### 1. 单节点停用 / 恢复自动处置
给指定节点打上如下标签后，该节点故障仍会被检测与记录（`STORE_ONLY`），但不会触发自动隔离、排空或修复：

```bash
# 停用单节点自动处置
kubectl label node <node-name> nvsentinel.dgxc.nvidia.com/managed=false

# 恢复单节点自动处置
kubectl label node <node-name> nvsentinel.dgxc.nvidia.com/managed-
```

### 2. 熔断触发后的排查与恢复
当隔离速率或同时隔离数达到阈值时，`fault-quarantine` 会进入 `TRIPPED` 状态并**暂停处理全部事件（包括节点恢复健康后的自动 uncordon）**，熔断不会自动复位：

```bash
# 1. 查看当前熔断状态
kubectl get cm circuit-breaker -n nvsentinel -o yaml

# 2. 排查误报原因，并对确认已恢复健康的节点手动解除隔离
kubectl uncordon <node-name>

# 3. 复位熔断器（CREATE 丢弃熔断期间积压事件，防二次触发；如需补处理可改为 RESUME）
kubectl patch cm circuit-breaker -n nvsentinel \
  --type=merge -p '{"data":{"status":"CLOSED","cursor":"CREATE"}}'

# 4. 滚动重启 fault-quarantine 使复位生效
kubectl rollout restart deployment/fault-quarantine -n nvsentinel
```

### 3. 离线部署说明
本 Chart 已内置 `.relok8s-images.yaml`（覆盖 46 条镜像引用），并将所有子 Chart 镜像路径提升至外层 `values.yaml`，可直接通过 DCE `charts-syncer` 完成离线镜像同步与私有仓库地址重定位。
