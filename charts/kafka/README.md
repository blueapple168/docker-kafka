# kafka

Apache Kafka 的 Helm chart，面向国产信创环境（统信 UOS Server 20 / 银河麒麟），
基于 **KRaft 模式**（无 ZooKeeper，Kafka 4.x 已彻底移除 ZooKeeper 支持）。

一份 chart 支持两种部署形态：

| 形态 | 结构 | Pod 数（默认） | 适用场景 |
| --- | --- | --- | --- |
| `combined` | broker 与 controller 合设 | 3 | 测试、开发、中小规模集群 |
| `separated` | controller 仲裁组 + broker 分离 | 3 + 3 | 生产环境，可分别扩缩容与资源隔离 |

镜像**完全可替换**：`image.registry` / `repository` / `variant` / `tag` / `digest`
都能覆盖，换成任意一份「沿用官方 apache/kafka 4.x docker 目录结构」的镜像即可。
默认指向 CNPC 内网制品库 `mcr.dev.mop.cnpc:8443/library/kafka:4.3.2-uos`，离线环境开箱可用。

安全能力内置且可组合：`auth.protocol` 一个开关切四档
（`PLAINTEXT` 无密码 / `SASL_PLAINTEXT` 密码认证 / `SSL` 只加密 / `SASL_SSL` 两者兼有），
SASL 支持 `PLAIN` 与 `SCRAM-SHA-256/512`，TLS 证书可由 chart 自签
（**默认 100 年有效期**）或使用你自备的 Secret，详见「认证与加密」。

## 基础镜像

默认从 CNPC 内网制品库拉取 `mcr.dev.mop.cnpc:8443/library/kafka`，
镜像本体是 [docker-kafka](https://github.com/blueapple168/docker-kafka) 里由 CI 构建、
再同步进内网的国产化镜像：

| 变体 | 完整镜像 | 内容 |
| --- | --- | --- |
| `jvm` | `mcr.dev.mop.cnpc:8443/library/kafka:4.3.2-uos` | 统信 UOS Server 20 1070a + Temurin JRE 25 + Kafka 4.3.2（含完整 `bin/*.sh` 工具） |
| `native` | `mcr.dev.mop.cnpc:8443/library/kafka:4.3.2-native-uos` | 统信 UOS Server 20 1070a + GraalVM AOT 原生二进制（无 JVM，启动快、内存占用低） |

tag 由 `Chart.appVersion`（当前 `4.3.2`）加变体后缀推导，所以 `image.tag` 默认留空 ——
写死 tag 之后 `--set image.variant=native` 就不再影响 tag 了。要升级版本，
改 `appVersion` 或直接 `--set image.tag=4.4.0-uos`。

> 内网制品库一般要求先登录。平台通常把 harbor 凭证挂在命名空间的 default
> ServiceAccount 上，chart 会自动继承；没有的话用 `image.pullSecrets` 显式指定。

两个变体的启动入口与配置约定完全一致，chart 只靠 `image.variant` 切换：

```
CMD /etc/kafka/docker/run
  → 读 KAFKA_* 环境变量，合并进 server.properties
  → kafka.docker.KafkaDockerWrapper setup（按 CLUSTER_ID 格式化存储）
  → kafka-server-start.sh（jvm）/ kafka.Kafka（native）启动
```

## chart 内的两份"约定文件"

| 文件 | 作用 |
| --- | --- |
| `values.schema.json` | 字段类型与取值校验。`helm lint` / `install` / `upgrade` 强制走这里，平台安装表单提交前也调它做预校验。 |
| `values.descriptor.yaml` | 平台安装表单的渲染描述（分组、控件类型、中英文标签与说明）。只负责"怎么显示"，不负责"合不合法"。 |

除这两份之外，`templates/_validate.tpl` 里还有一层**语义校验**，专门拦 schema 表达不了的问题：

- `controller.replicaCount` 填了偶数 → 直接拒绝（4 副本和 3 副本一样只容忍 1 个故障，白占资源）；
- `separated` 模式下 controller 与 broker 的 `node.id` 区间重叠 → 拒绝，并打印两段区间；
- `broker.external.enabled=true` 但没填 `hostPattern` → 拒绝（否则客户端拿到集群内 Pod DNS，连不上）；
- `clusterId` 长度不是 22 或含非法字符 → 拒绝。

## 安装

```bash
# 1) 合设模式（默认，3 个 Pod）
helm install kafka ./charts/kafka -n middleware --create-namespace

# 2) 分离模式（3 controller + 3 broker，生产推荐）
helm install kafka ./charts/kafka -n middleware --create-namespace \
  --set mode=separated

# 3) 指定集群 ID / 存储规格（镜像默认就是内网制品库，不用写）
helm install kafka ./charts/kafka -n middleware --create-namespace \
  --set clusterId=5L6g3nShT-eMCtK--X86sw \
  --set broker.persistence.storageClass=nfs-client \
  --set broker.persistence.size=200Gi
```

## 两种部署形态的差别

| 项 | `combined` | `separated` |
| --- | --- | --- |
| `process.roles` | `broker,controller` | controller 节点 `controller`，broker 节点 `broker` |
| StatefulSet | `<release>-kafka` | `<release>-kafka-controller` + `<release>-kafka-broker` |
| Pod 名 | `kafka-0` … | `kafka-controller-0` … / `kafka-broker-0` … |
| node.id | `broker.nodeIdBase + 序号`（默认 100、101、102） | controller `0,1,2`；broker `100,101,102` |
| 监听端口 | 9092（broker）+ 9093（controller） | controller 只有 9093；broker 只有 9092 |
| 资源规格 | 由 `broker.*` 决定 | controller 与 broker 各自独立配置 |
| 扩缩容 | 改 `broker.replicaCount`，同时影响仲裁组 | broker 可独立扩容，controller 保持 3 副本不动 |

两种形态共用同一套镜像、持久化、探针、Service 与卸载清理逻辑。

## 部署形态切换

**不支持原地切换。** PVC 里的 `meta.properties` 记着该节点的 `cluster.id` 与 `node.id`，
换形态后角色和编号全变，Kafka 会直接拒绝启动（`Inconsistent clusterId` / `Duplicate node id`）。

要换形态只能重建：

```bash
helm uninstall kafka -n middleware          # cleanup.enabled=true 会连 PVC 一起删掉
helm install kafka ./charts/kafka -n middleware --set mode=separated
```

数据迁移请走 Kafka 自带的 `kafka-reassign-partitions.sh` 或 MirrorMaker，
不要试图复用旧 PVC。

## 镜像替换

镜像地址由四段拼成，任意一段都能改：

```yaml
image:
  registry: mcr.dev.mop.cnpc:8443   # 留空则直接用 repository
  repository: library/kafka
  variant: jvm                      # jvm | native
  tag: ""                           # 留空 → <appVersion>-uos / <appVersion>-native-uos
  digest: ""                        # 填了就忽略 tag，形如 sha256:...
```

默认拼出来就是 `mcr.dev.mop.cnpc:8443/library/kafka:4.3.2-uos`。几个常见组合：

```bash
# 换回公网镜像（内网没有制品库、或想直连上游时）
--set image.registry=ghcr.io --set image.repository=blueapple168/kafka

# 换成 native 变体（启动更快、内存占用更低，但没有 bin/*.sh 工具脚本）
--set image.variant=native

# 升级到新版本（默认 4.3.2，这里显式拉到 4.4.0）
--set image.tag=4.4.0-uos

# 只换仓库、镜像名不同（例如平台上按项目分库）
--set image.registry=harbor.corp.local --set image.repository=middleware/kafka

# 锁定到不可变 digest（tag 被覆盖推送也能保证拉到同一份镜像）
--set image.digest=sha256:...
```

替换镜像的前提：镜像必须沿用官方目录结构（`/etc/kafka/docker/run` + `KAFKA_*` 环境变量 +
`CLUSTER_ID`）。Bitnami 的 kafka 镜像目录结构不同（`/opt/bitnami/kafka`、`KAFKA_CFG_*`），
**不能直接替换**。

## JVM 与内存：堆 = min(limit × 比例, 绝对上限)

容器里给 JVM 配堆，写 `-Xmx4g` 是最常见的错误做法 —— 它和 `resources.limits.memory`
是两个互不知情的数字，改一个忘了另一个，结果要么浪费一半内存，要么被 OOMKill。
但**只用百分比也是错的**：`-XX:MaxRAMPercentage` 表达不了"不超过 6 GB"，
limit 给到 32Gi 时 50% 就是 16Gi，OS 页缓存被挤光，读写全落盘。

所以 chart 做的是两级推导：

```yaml
jvm:
  maxRAMPercentage: 50.0        # 第一级：占 limit 的比例
  initialRAMPercentage: 50.0
  maxHeap: "6Gi"                # 第二级：绝对上限
  exitOnOutOfMemoryError: true
```

| broker limit | 50% 算出来 | 实际下发 |
| --- | --- | --- |
| 4Gi | 2Gi | `-XX:MaxRAMPercentage=50.0 -XX:InitialRAMPercentage=50.0` |
| 8Gi | 4Gi | 同上 |
| 12Gi | 6Gi | 同上（正好等于上限，不算触顶） |
| 16Gi | 8Gi | `-Xmx6144m -Xms6144m`（触顶，改用固定值） |
| 32Gi | 16Gi | `-Xmx6144m -Xms6144m` |

改 `resources.limits.memory` 堆就跟着变，**不需要动任何 JVM 参数**。

### 为什么是 50% 和 6 GB

三个一手来源指向同一个结论：

| 来源 | 说法 |
| --- | --- |
| [Apache Kafka 官方 java-version 页](https://kafka.apache.org/44/operations/java-version) | 推荐参数直接写死 `-Xmx6g -Xms6g` |
| [Confluent 生产部署指南](https://docs.confluent.io/platform/current/kafka/deployment.html) | "堆不需要超过 6 GB，32 GB 机器上文件系统缓存可达 28–30 GB" |
| [Strimzi 文档](https://strimzi.io/docs/operators/latest/full/configuring) | Kafka 默认堆 = 可用内存的 **50%**，**上限 5 GB**；并警告"做大量磁盘 I/O 的容器，request 应显著高于 JVM 实际占用" |

JVM 除堆之外还要吃 Metaspace、Code Cache、直接内存、线程栈（Kafka 线程不少），
Kafka 更重度依赖 OS 页缓存来加速读写。堆占满 limit 的结果就是被 OOMKill，
或者页缓存被挤到接近零。

| limit | 50% 堆 | 留给非堆 + 页缓存 | 评价 |
| --- | --- | --- | --- |
| 2Gi | 1Gi | 1Gi | 偏紧，非堆约 300Mi |
| 4Gi | 2Gi | 2Gi | 小集群合适 |
| 8Gi | 4Gi | 4Gi | **默认值**，均衡 |
| 16Gi | 8Gi → 封顶 6Gi | 10Gi | 封顶开始生效 |
| 32Gi | 16Gi → 封顶 6Gi | 26Gi | 页缓存充裕 |

`maxHeap` 留空就是不封顶（只按百分比）。除非你确认节点上除了 Kafka 没别的东西，
否则不建议留空。

### 为什么 `-Xmx` 要换算成 `m`

JVM 只认 `k/K/m/M/g/G` 和纯字节数，**不认 `Gi`**（Strimzi 文档专门强调过这点：
`Gi is not a valid unit suffix`）。而 Kubernetes 的 limit 用 `Gi`。
所以 `jvm.maxHeap: 6Gi` 内部会先换算成 MiB，再以 `-Xmx6144m` 形式下发。
你填 `6144Mi` / `6G` / `6144M` 都一样，只有写错（例如 `6GB`）会在渲染阶段被拦下来。

### 为什么触顶时 `initialRAMPercentage` 失效

触顶后堆是固定值，`-Xms` 直接等于 `-Xmx` —— 这正好是 Kafka 官方推荐的写法，
启动后不再分配堆内存。没触顶时，`initial < max` 会让 G1 在两者之间伸缩堆，
伸缩会触发 Full GC；想彻底避免就把 `initialRAMPercentage` 设成和 `maxRAMPercentage` 相同
（默认值已经相同）。

`initial > max` 会被 `_validate.tpl` 直接拒绝（JVM 自己也会报
`Initial heap size set to a larger value than the maximum heap size`）。

### 想固定堆怎么办

`broker.heapOpts` / `controller.heapOpts` 是逃生口：填了就**完全替换**自动推导的结果。

```yaml
broker:
  heapOpts: "-Xmx4g -Xms4g"   # 填了之后不再注入 MaxRAMPercentage，也不再受 maxHeap 约束
```

除非确实有「堆必须固定、不能随 limit 变」的理由，否则留空。

### 顺带修掉的一个上游坑

`kafka-run-class.sh` 自带一套 GC 默认值，但它只在 `KAFKA_JVM_PERFORMANCE_OPTS`
**为空**时才套用。而镜像的 `docker/jvm/launch` 在 `exec kafka-server-start.sh` 之前，
总会把这个变量拼成 `"<原值> -XX:SharedArchiveFile=/opt/kafka/kafka.jsa"` ——
于是变量永远非空，那套默认值**被静默丢掉了**。

chart 因此在 `jvm.performanceOpts` 里按官方基线显式写全：

```
-XX:+UseG1GC -XX:MaxGCPauseMillis=20 -XX:InitiatingHeapOccupancyPercent=35
-XX:+ExplicitGCInvokesConcurrent -XX:MetaspaceSize=96m -XX:G1HeapRegionSize=16M
-XX:MinMetaspaceFreeRatio=50 -XX:MaxMetaspaceFreeRatio=80 -Djava.awt.headless=true
```

### 不要抄别的镜像的 `JAVA_OPTS`

本镜像的 `kafka-run-class.sh` 只认 `KAFKA_HEAP_OPTS` / `KAFKA_JVM_PERFORMANCE_OPTS` /
`KAFKA_OPTS` / `KAFKA_JMX_OPTS` / `KAFKA_GC_LOG_OPTS`，**`JAVA_OPTS` 完全不会被读取**。
网上流传的那一套抄进来等于没写，其中几条本身也是多余的：

| 参数 | 结论 |
| --- | --- |
| `-XX:+UseContainerSupport` | 已在默认值里 |
| `-XX:MaxRAMPercentage=80.0` | 不采用。Kafka 堆有 5–6 GB 上限，80% 会挤掉页缓存 |
| `-Djava.security.egd=file:/dev/./urandom` | JDK 9+ 的 `SecureRandom` 已走 `getrandom()`，不再用 egd；`/./` 是 JDK 8 时代绕 bug 的写法，纯死代码 |
| `-Dsun.jnu.encoding=UTF-8` | **无效**。它是只读属性，由 locale 决定，命令行设置会被忽略（可用 `-XshowSettings:properties` 自证） |
| `-Dfile.encoding=UTF-8` | JDK 18+（JEP 400）默认就是 UTF-8，冗余但无害 |
| `-Duser.country=CN -Duser.language=zh` | 只改 `Locale.getDefault()`，Kafka 日志是硬编码英文，收益接近零 |

编码这件事在镜像层面已经解决了：`docker/jvm/Dockerfile-uos` 里有
`ENV LANG=C.UTF-8 LANGUAGE=C.UTF-8 LC_ALL=C.UTF-8`，`sun.jnu.encoding` 因此是 UTF-8。
真要改 locale，改镜像的 `ENV`，不要在 JVM 参数上折腾。

### native 变体

native 镜像是 GraalVM AOT 编译出的单个二进制（`/opt/kafka/kafka.Kafka`），**没有 JVM**，
`docker/native/launch` 也不读 `KAFKA_HEAP_OPTS` / `KAFKA_JVM_PERFORMANCE_OPTS`。
所以 `variant=native` 时 chart 一个 JVM 参数都不注入，`jvm.*` 与 `heapOpts` 全部忽略。

### 核对实际生效的参数

java 进程是容器里的 PID 1，不用装 `ps`：

```bash
kubectl -n middleware exec -it kafka-0 -- tr '\0' '\n' < /proc/1/cmdline | grep -E 'Xmx|RAMPercentage|MaxGCPause'
```

## 机架感知：打散不等于副本跨区

这两件事经常被混为一谈，但只做第一件**不安全**：

| | 拓扑打散 | `broker.rack` |
| --- | --- | --- |
| 作用 | 保证 Pod 落到不同可用区 | 让 Kafka 把一个分区的副本跨机架摆放 |
| 解决 | 挂一个区不会全挂（可用性） | 挂一个区不丢数据（持久性） |
| 谁来做 | Kubernetes 调度器 | Kafka 自己的副本放置逻辑 |

**只打散不设 `broker.rack` 时，Kafka 认为所有 broker 在同一机架，同一分区的 3 个副本
仍可能挤在同一个可用区 —— 那个区挂掉就丢数据。**

```yaml
rackAwareness:
  topologyKey: topology.kubernetes.io/zone   # 留空 = 关闭
  readNodeLabel: true                        # 需要 ClusterRole(nodes get)
  whenUnsatisfiable: DoNotSchedule
```

### 为什么需要 ClusterRole

一个 StatefulSet 的所有 Pod 共用同一份模板，env 值没法按 Pod 变，所以
`KAFKA_BROKER_RACK` 不能在模板里写死。唯一正确的做法是在**启动时**读所在 Node 的标签：

```bash
_node=$(curl ... "https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT/api/v1/nodes/$POD_NODE")
export KAFKA_BROKER_RACK=<从 _node 里取出 topologyKey 对应的标签值>
exec /etc/kafka/docker/run
```

Node 是集群级资源，只能靠 `ClusterRole` 授权。chart 只给 `nodes` 的 `get`，
不碰 `list`/`watch`，也不碰任何命名空间内资源；并且**只在 `readNodeLabel=true` 时创建**，
默认不产生任何集群级对象。

集群不允许创建 ClusterRole 时，保持 `false`，改用 `kafka.config` 手工设 `broker.rack`
（所有 broker 同一个值，只在单机架场景下有意义）。

### `whenUnsatisfiable` 怎么选

- `DoNotSchedule`（默认，硬约束）：只有 1 个可用区时也不会卡住调度（skew 恒为 0），
  但如果你同时配了和拓扑冲突的 `nodeSelector`，Pod 会 Pending。
- `ScheduleAnyway`（软约束）：一定调度得出去，但可能全挤在一个区。

### 前提：Node 上真的有这个标签

```bash
kubectl get nodes -L topology.kubernetes.io/zone
```

标签不存在时 broker 会**启动失败**并打印明确错误（不会带着错误的 rack 静默跑起来）。

## 配置注入方式

chart **不渲染 server.properties**。官方镜像的约定是：把所有配置写成 `KAFKA_<大写_下划线>`
环境变量，启动时由镜像自己合并进 `server.properties`。所以：

```yaml
kafka:
  # 键写 Kafka 原始配置名（含点号），chart 会转成 KAFKA_<大写_下划线>
  config:
    log.retention.hours: "72"
    compression.type: lz4
    auto.create.topics.enable: "false"
    num.partitions: "12"

  # 需要 valueFrom / 特殊变量名时用 extraEnv（controller 与 broker 都会带上）
  extraEnv:
    - name: KAFKA_LOG4J_OPTS
      value: -Dlog4j2.configurationFile=file:/opt/kafka/config/log4j2.yaml
```

以下键 chart **已按 broker 副本数自动给出合理默认值**（镜像里全是 1，3 broker 集群
用 RF=1 建内部主题等于把容错能力白白丢掉），在 `kafka.config` 里填即可覆盖：

| 配置键 | 默认值 |
| --- | --- |
| `num.partitions` | `3` |
| `auto.create.topics.enable` | `false` |
| `default.replication.factor` | `min(3, broker 副本数)` |
| `min.insync.replicas` | `min(2, broker 副本数)` |
| `offsets.topic.replication.factor` | `min(3, broker 副本数)` |
| `transaction.state.log.replication.factor` | `min(3, broker 副本数)` |
| `transaction.state.log.min.isr` | `min(2, broker 副本数)` |
| `share.coordinator.state.topic.replication.factor` | `min(3, broker 副本数)` |
| `share.coordinator.state.topic.min.isr` | `min(2, broker 副本数)` |

`node.id`、`advertised.listeners`、`listeners`、`controller.quorum.voters`、`CLUSTER_ID`
由 chart 托管，不要在 `kafka.config` 里覆盖。

`metadata.version` 有专用字段 `kafka.metadataVersion`（会同时注入 broker 与 controller），
不要在 `kafka.config` 里重复设置 —— 两者同时存在会在渲染阶段被拦下。

### `auto.create.topics.enable` 为什么默认关掉

Kafka 的出厂值是 `true`：客户端往一个不存在的 topic 写数据，broker 会**自动建一个
RF=1、分区数等于 `num.partitions` 的主题**。在 3 副本集群上这等于埋雷 ——
拼错一个 topic 名，你得到的是一个没有冗余的主题，而且没有任何报错。

生产环境一律显式建主题（`KafkaTopic` / `kafka-topics.sh`），所以这里默认 `false`。
确有需要就在 `kafka.config` 里改回 `true`。

## StorageClass 自动探测

`broker.persistence.storageClass` 与 `controller.persistence.storageClass` 各自独立探测，
优先级：

1. values 显式指定（填 `-` 表示 `storageClassName: ""`，即不指定）
2. 集群里带 `storageclass.kubernetes.io/is-default-class=true` 的 StorageClass
3. 按 `autoDetect.prefer`（默认 `nfs` → `local-path` → `csi` → `nfs-client`）子串匹配
4. 名称排序后的第一个 StorageClass
5. 都没有 → 不写 `storageClassName`，交给集群默认准入

`helm template`（离线渲染）时 `lookup` 返回空，只会走 1) 或回落到空字符串，属预期行为。

## 集群外访问

默认只在集群内可用。要开放给集群外客户端：

```bash
helm upgrade kafka ./charts/kafka -n middleware \
  --set broker.external.enabled=true \
  --set broker.external.type=NodePort \
  --set 'broker.external.nodePorts={30092,30093,30094}' \
  --set broker.external.advertisedPort=30092 \
  --set 'broker.external.hostPattern=kafka-{ordinal}.corp.example.com'
```

开启后：

1. broker 增加一个 `EXTERNAL` 监听器（端口 `kafka.externalPort`，默认 9094）；
2. **每个 broker Pod 单独渲染一个 Service**，用 `statefulset.kubernetes.io/pod-name` 精确选中；
3. `advertised.listeners` 追加 `EXTERNAL://<hostPattern 展开>:<advertisedPort>`。

为什么必须一个 Pod 一个 Service：Kafka 客户端 bootstrap 之后拿到的是**每个 broker 自己的**
advertised 地址，然后直连那个地址。3 个 broker 挂在一个 Service 后面会被负载均衡到
"不是它想连的那个 broker"，表现为反复重连、元数据刷新失败。

两个必须注意的点：

- `hostPattern` 展开后的域名必须能被**集群外客户端**解析（DNS 或 hosts）；
- NodePort 自动分配时你无法提前知道端口，必须把 `advertisedPort` 手工填成分配到的值，
  否则客户端拿到的地址是错的 —— 生产环境建议显式指定 `nodePorts`。

## 认证与加密

### 一个开关决定四件事

`auth.protocol` 同时决定「要不要密码」和「要不要加密」，监听器名字就叫协议名：

| `auth.protocol` | 密码认证 | 链路加密 | 适用场景 |
| --- | --- | --- | --- |
| `PLAINTEXT`（默认） | 无 | 无 | 可信内网、测试、迁移前的基线 |
| `SASL_PLAINTEXT` | 有 | 无 | 内网已隔离、只要求身份认证 |
| `SSL` | 无（可选双向证书） | 有 | 合规要求"传输加密"，账号体系另走 IAM |
| `SASL_SSL` | 有 | 有 | 生产推荐 |

```bash
# 1) 无密码（默认，什么都不用加）
helm install kafka ./charts/kafka -n middleware

# 2) 密码认证，不加密
helm install kafka ./charts/kafka -n middleware \
  --set auth.protocol=SASL_PLAINTEXT

# 3) 只加密，不做密码认证（要真正认证就加 tls.clientAuth=required）
helm install kafka ./charts/kafka -n middleware \
  --set auth.protocol=SSL --set tls.clientAuth=required

# 4) 密码认证 + 加密（生产）。初始密码已内置，装完直接能用
helm install kafka ./charts/kafka -n middleware \
  --set auth.protocol=SASL_SSL

# 5) 想自己定密码就写进 values 文件（20 位、含特殊字符；别用逗号/等号/引号）
cat > my-values.yaml <<'YAML'
auth:
  protocol: SASL_SSL
  sasl:
    interBrokerPassword: My@Broker2026#Aa1
    users:
      - username: admin
        password: My@Admin2026#Aa12
        superUser: true
      - username: app
        password: My@App2026#Aa1234
YAML
helm install kafka ./charts/kafka -n middleware -f my-values.yaml
```

> 改 `auth.sasl.users` 请用 values 文件，**不要用 `--set auth.sasl.users[0].password=...`** ——
> `--set` 碰到列表下标会整个重建该数组，`username` 等字段会被丢掉，其余账号也会一起消失。

选 `PLAINTEXT` 或 `SSL` 时 `auth.sasl` 整段被忽略，chart 不会渲染认证 Secret，
容器里也不会出现任何 SASL 环境变量 —— 这就是"无密码"那一档的实现方式，
不需要额外的 `auth.enabled: false`。

### SASL：账号从哪来

`auth.sasl.mechanism` 三选一：

| 机制 | 凭据存放位置 | 改密码 | 备注 |
| --- | --- | --- | --- |
| `PLAIN` | JAAS 文件（`/etc/kafka/secrets/broker_jaas.conf`） | 改 values 后重启即可 | 配置最直观，但凭据随文件明文落盘 |
| `SCRAM-SHA-256` | 集群元数据（`__cluster_metadata`） | **改 values 不生效**，需 `kafka-configs --alter` | 不落配置文件 |
| `SCRAM-SHA-512`（默认） | 同上 | 同上 | 摘要更强 |

### 初始密码：选中密码认证就已经给你了

不需要先想密码 —— 只要把 `auth.protocol` 设成 `SASL_*`，chart 已经带好三个
**20 位、含特殊字符**的初始密码，装完直接能连：

| 账号 | 用途 | 默认密码 |
| --- | --- | --- |
| `broker` | broker 之间互连（集群内部） | `Kafka@Broker2026#Aa1` |
| `admin` | 客户端，默认 `superUser: true` | `Kafka@Admin2026#Aa12` |
| `app` | 客户端，示例业务账号 | `Kafka@App2026#Aa1234` |

三条规则：

- **长度**：至少 8 位，默认 20 位；
- **特殊字符**：默认密码都含 `@` 与 `#`；把密码留空时随机生成的也是 20 位且
  保证至少含一个特殊字符（`! @ # % ^ & * + - _` 之一）；
- **字符集**：不能含空白、逗号、方括号、等号、双引号。这些字符会破坏
  `STORAGE_FORMAT_ARGS` 的参数切分、`--add-scram` 的 `[name=..,password=..]`
  解析，或 JAAS 里的 `password=".."` —— chart 会直接渲染失败并指出是哪个账号。

取当前生效的密码：

```bash
kubectl -n middleware get secret kafka-auth \
  -o jsonpath='{.data.credentials\.txt}' | base64 -d
```

> **正式环境请改掉初始密码。** `PLAIN` 机制改完 values 重启即生效；
> `SCRAM` 机制改 values **不生效**，必须按下一节的顺序在集群侧轮换。
> `helm install` 时的 NOTES 也会提醒你当前还在用默认密码。

把密码留空则随机生成 20 位（同样保证含特殊字符），并在 `helm upgrade` 时从
已存在的 Secret 读回，不会把在跑的集群打断。

### SCRAM 的引导死锁，以及为什么改密码不生效

这是本 chart 里最容易踩的一处，值得单独说清楚。

SCRAM 用户不是配置文件里的静态条目，而是存在 `__cluster_metadata` 里的记录。
首次启动时库里还没有任何用户 —— broker 自己都认证不了，形成死锁。

官方镜像留了一个口子：环境变量 `STORAGE_FORMAT_ARGS` 会被原样追加到
`kafka-storage format` 的参数里（它刻意不带 `KAFKA_` 前缀，所以不会被当成
`server.properties` 的配置项）。chart 于是把 `--add-scram` 塞进去：

```
STORAGE_FORMAT_ARGS=--add-scram SCRAM-SHA-512=[name=broker,password=xxx] --add-scram ...
```

格式化只在**第一次启动**发生，之后启动会跳过（检测到已格式化）。所以：

- 首次安装：用户被一次性种进元数据日志，集群正常起来；
- **改 values 里的密码：没有任何效果**，broker 仍按旧摘要认证；
- 轮换密码必须走 `kafka-configs --alter`，或者卸载重装（会丢数据）。

轮换顺序是"先改集群，再改 values"：

```bash
kubectl -n middleware exec -it kafka-0 -- \
  /opt/kafka/bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter \
  --add-config 'SCRAM-SHA-512=[password=新密码]' \
  --entity-type users --entity-name admin
# 再把 values 里的密码同步改掉，让下次重装与当前集群一致
```

`PLAIN` 机制没有这个问题：用户就在 JAAS 文件里，改 values 重启即生效。

> `separated` 模式下 `STORAGE_FORMAT_ARGS` 只注入 controller 的 StatefulSet ——
> 元数据日志归 controller 所有，打在 broker 上是无效的（`Formatter` 只在有
> controller 角色的节点上写 bootstrap records，broker-only 节点解析完就丢弃）。

### TLS：证书怎么来

只有协议名里带 `SSL` 才会启用，不需要额外的 `tls.enabled` ——
避免"协议说 PLAINTEXT、TLS 段却开着"这种自相矛盾的配置。

**`certSource: auto`（默认）** —— chart 自己签：

- `genCA` 生成自签 CA，`genSignedCert` 按角色签服务端证书；
- 有效期 `tls.validityDays`，**默认 36500 天 = 100 年**，自签场景下等于不过期；
- SAN 覆盖该角色**所有 Pod** 的 FQDN 通配
  （`*.<sts>-headless.<ns>.svc.<clusterDomain>` 等），所以 3 副本共用一张证书；
- `helm upgrade` 时两个 Secret 都已存在就原样复用，不重签，客户端信任链不会断；
- 想强制换证：`kubectl delete secret kafka-tls-ca kafka-tls-broker` 后再 upgrade。

```bash
kubectl -n middleware get secret kafka-tls-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > ca.crt
```

**`certSource: existing`** —— 用你自备的 Secret。该 Secret 会被挂到
`/etc/kafka/secrets`，键名必须与下面这些字段对得上（默认值沿用官方镜像的约定）：

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| `tls.keystoreFilename` | `kafka.keystore.p12` | 密钥库文件 |
| `tls.keystoreCredentialsFile` | `kafka_keystore_creds` | 文件内容就是密钥库密码明文 |
| `tls.keyCredentialsFile` | `kafka_keystore_creds` | 私钥密码，PKCS12 通常与上面相同 |
| `tls.truststoreFilename` | `kafka.truststore.p12` | 信任库文件 |
| `tls.truststoreCredentialsFile` | `kafka_truststore_creds` | 文件内容就是信任库密码明文 |

> 信任库是**无条件需要**的，哪怕 `tls.clientAuth=none`。`clientAuth` 只管
> "要不要校验客户端证书"，而 broker 之间互连时自己也是客户端，仍要校验对端的
> 服务端证书；不配信任库就会去翻 JVM 自带的 `cacerts`，自签 CA 不在里面，握手直接失败。

### 为什么 auto 模式要多跑一个初始化容器

因为 **PEM 没法直接喂给这个镜像**，这不是设计选择，是被逼出来的：

1. 镜像的 `configure` 脚本一旦发现 `advertised.listeners` 里有 `SSL://`，
   就强制要求 `KAFKA_SSL_KEYSTORE_FILENAME` 与 `KAFKA_SSL_KEYSTORE_CREDENTIALS`
   同时存在，并把口令文件内容塞进 `ssl.keystore.password`；
2. 而 Kafka 对 PEM 类型明确禁止设置 `ssl.keystore.password`：
   `DefaultSslEngineFactory: "SSL key store password cannot be specified with PEM format"`。

两者直接冲突，配置层面绕不过去。所以 chart 的做法是：Helm 生成 PEM →
初始化容器 `secrets-init` 用 `openssl` 转成 PKCS12 → broker 按 PKCS12 启动。

代价是镜像里必须有 `openssl`。缺失时初始化容器会**直接报错并给出三条解法**
（换镜像 / 设 `tls.initImage` / 改用 `certSource=existing`），不会静默降级成明文。

### 客户端配置

```properties
# client.properties —— SASL_SSL
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required \
  username="app" password="<从 credentials.txt 查到的密码>";
ssl.truststore.location=/etc/kafka/client/truststore.p12
ssl.truststore.password=<密钥库口令>
ssl.truststore.type=PKCS12
```

```bash
kafka-topics.sh --bootstrap-server kafka-broker.middleware.svc.cluster.local:9092 \
  --command-config client.properties --list
```

容器内自测时，把 `client.properties` 放到 `/etc/kafka/secrets/` 下即可
（该目录由 chart 管理，额外文件建议用 `extraVolumeMounts` 挂进去）。

### ACL 鉴权（可选）

`auth.authorization.enabled=true` 启用 KRaft 内置的 `StandardAuthorizer`，
默认拒绝（`allow.everyone.if.no.acl.found=false`）。此时只有超级用户能用：

- inter-broker 账号（必须在内，否则 broker 自己都读写不了元数据）；
- `auth.sasl.users[].superUser: true` 的账号；
- `auth.authorization.superUsers` 里额外列出的账号。

其余账号必须显式授权：

```bash
kubectl -n middleware exec -it kafka-0 -- /opt/kafka/bin/kafka-acls.sh \
  --bootstrap-server localhost:9092 --command-config /etc/kafka/secrets/client.properties \
  --add --allow-principal User:app --operation All \
  --topic app- --resource-pattern-type prefixed
```

不开 ACL 也能用 —— 密码认证解决"你是谁"，ACL 解决"你能干什么"，两者独立。

### 常见坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 改了 `auth.sasl.*.password` 后客户端连不上 | SCRAM 用户已固化在元数据里，改 values 不生效 | 走 `kafka-configs --alter` 轮换 |
| 渲染报「含字符 `,` / `=` / `"` / 空白」 | 这些字符会破坏 `--add-scram` 或 JAAS 解析 | 换用 `@ # ! % ^ & * + - _` 一类特殊字符 |
| 外部客户端 TLS 握手失败（PKIX / no subject alternative names） | 自签证书的 SAN 只有集群内 Pod FQDN | 把外部域名加进 `tls.extraDnsNames` |
| 初始化容器报"没有 openssl" | 镜像不带 openssl | 换镜像或设 `tls.initImage` |
| 开启 ACL 后一切操作被拒 | 没有给账号授权 | 用 `kafka-acls.sh` 授权，或把账号设为超级用户 |
| Pod 起不来，`CreateContainerConfigError` | `certSource=existing` 的 Secret 缺键（口令文件等） | 按上面的字段表补齐 |

## 验证

```bash
# Pod 状态
kubectl -n middleware get pod -l app.kubernetes.io/instance=kafka -o wide

# 启动日志（能看到 node.id 与 advertised.listeners 的实际取值）
kubectl -n middleware logs kafka-0 -f

# 集群 ID
kubectl -n middleware get secret kafka-cluster-id -o jsonpath='{.data.cluster-id}' | base64 -d; echo

# 仲裁组状态（jvm 变体）
kubectl -n middleware exec -it kafka-controller-0 -- \
  /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-controller \
  localhost:9093 describe --status

# 列出 topic / 生产消费自测（jvm 变体）
kubectl -n middleware exec -it kafka-broker-0 -- \
  /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --list
kubectl -n middleware exec -it kafka-broker-0 -- \
  /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
  --create --topic demo --partitions 3 --replication-factor 3
```

> `native` 变体镜像里没有 `bin/*.sh`（只有 `kafka.Kafka` 一个二进制），
> 上面带 `bin/` 的命令只适用于 `jvm` 变体；native 请用外部客户端连引导地址验证。

应用侧引导地址（集群内）：

```
kafka-broker.middleware.svc.cluster.local:9092
```

## 关键参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `mode` | `combined` | 部署形态，`combined` / `separated`，**部署后不可原地切换** |
| `clusterId` | `""` | KRaft 集群 ID，留空自动生成并写入 Secret，升级复用 |
| `image.registry` | `mcr.dev.mop.cnpc:8443` | 镜像仓库，留空则直接用 repository |
| `image.repository` | `library/kafka` | 镜像名 |
| `image.variant` | `jvm` | `jvm` / `native` |
| `image.tag` | `""` | 留空按 appVersion + variant 推导，默认 `4.3.2-uos` |
| `image.digest` | `""` | 填了就忽略 tag |
| `kafka.brokerPort` | `9092` | 客户端端口 |
| `kafka.controllerPort` | `9093` | 仲裁端口，仅集群内部 |
| `kafka.externalPort` | `9094` | 外部访问端口 |
| `kafka.logDirs` | `/var/lib/kafka/data` | 数据目录（同时是 PVC 挂载点） |
| `kafka.config` | `{}` | 任意 Kafka 配置，键用原始配置名 |
| `kafka.extraEnv` | `[]` | 额外环境变量（两种角色都会带上） |
| `controller.replicaCount` | `3` | controller 副本数，必须奇数 |
| `controller.nodeIdBase` | `0` | controller 的 node.id 起始值 |
| `controller.heapOpts` | `""` | 堆参数覆盖项；留空 = 按 limit 百分比推导（native 忽略） |
| `controller.persistence.size` | `10Gi` | controller 单节点容量 |
| `broker.replicaCount` | `3` | broker 副本数（combined 模式下即 Pod 总数） |
| `broker.nodeIdBase` | `100` | broker 的 node.id 起始值 |
| `broker.heapOpts` | `""` | 堆参数覆盖项；留空 = 按 limit 百分比推导（native 忽略） |
| `broker.persistence.size` | `50Gi` | broker 单节点容量 |
| `broker.service.port` | `9092` | 引导 Service 端口 |
| `broker.external.enabled` | `false` | 开启集群外访问 |
| `podSecurityContext.*` | `1000` | 运行用户 / 组 / fsGroup，须与镜像 appuser 一致 |
| `podAntiAffinity.enabled` | `true` | 副本尽量分散到不同宿主机 |
| `podDisruptionBudget.enabled` | `false` | 节点维护时保护可用性 |
| `networkPolicy.enabled` | `false` | controller 端口永远只放行本 release |
| `podManagementPolicy` | `Parallel` | KRaft 冷启动必需，非必要不要改 |
| `updateStrategy.type` | `RollingUpdate` | 生产升级建议临时改 `OnDelete` |
| `auth.protocol` | `PLAINTEXT` | `PLAINTEXT` / `SASL_PLAINTEXT` / `SSL` / `SASL_SSL` |
| `auth.sasl.mechanism` | `SCRAM-SHA-512` | `PLAIN` / `SCRAM-SHA-256` / `SCRAM-SHA-512` |
| `auth.sasl.interBrokerUsername` | `broker` | broker 互连账号，不能与客户端账号重名 |
| `auth.sasl.interBrokerPassword` | `Kafka@Broker2026#Aa1` | broker 互连密码，20 位初始值，上线前改掉 |
| `auth.sasl.users` | `admin` / `app` | 客户端账号，密码默认 20 位含特殊字符，留空则随机生成 |
| `auth.authorization.enabled` | `false` | 启用 ACL 鉴权（默认拒绝） |
| `auth.existingSecret` | `""` | 使用已有认证 Secret |
| `tls.certSource` | `auto` | `auto` 自签 / `existing` 自备 |
| `tls.validityDays` | `36500` | 服务端证书有效期，100 年 |
| `tls.caValidityDays` | `36500` | CA 有效期，须 ≥ `validityDays` |
| `tls.clientAuth` | `none` | `none` / `requested` / `required` |
| `tls.extraDnsNames` | `[]` | 额外 SAN，外部访问必填 |
| `tls.initImage` | `""` | 初始化容器镜像，留空复用主镜像 |
| `tls.initResources` | `50m/64Mi → 200m/256Mi` | TLS 初始化容器资源，四项齐全 |
| `cleanup.enabled` | `true` | 卸载时自动回收 PVC 与 cluster-id Secret |
| `jvm.maxRAMPercentage` | `50.0` | 堆上限占容器 limit 的百分比，改 limit 即改堆 |
| `jvm.maxHeap` | `6Gi` | 堆的绝对上限，`堆 = min(limit × 百分比, 本值)`；留空 = 不封顶 |
| `jvm.initialRAMPercentage` | `50.0` | 初始堆占 limit 的百分比，须 ≤ 上一项；等于它可避免堆伸缩 Full GC |
| `jvm.exitOnOutOfMemoryError` | `true` | 堆 OOM 直接退出，交给 kubelet 重启 |
| `jvm.performanceOpts` | G1 + `MaxGCPauseMillis=20` … | 显式写全，补回被镜像 launch 脚本冲掉的默认值 |
| `jvm.extraOpts` | `""` | 追加的 JVM 参数，例如堆转储开关 |
| `rackAwareness.topologyKey` | `""` | 机架拓扑键，留空 = 关闭；多可用区填 `topology.kubernetes.io/zone` |
| `rackAwareness.readNodeLabel` | `false` | 读 Node 标签设置 `broker.rack`，需要 ClusterRole(nodes get) |
| `rackAwareness.whenUnsatisfiable` | `DoNotSchedule` | 拓扑打散严格程度，可选 `ScheduleAnyway` |
| `kafka.metadataVersion` | `""` | KRaft 元数据版本，留空跟随镜像默认；生产建议 pin，如 `4.3-IV0` |

## 卸载清理

`helm uninstall` 只会删掉它自己渲染出来的对象。StatefulSet 的 `volumeClaimTemplates`
生成的 PVC 不归 helm 管，会永久残留；`cluster-id` Secret 带
`helm.sh/resource-policy: keep`（保证"卸载→重装"能接上旧数据），也不会自动删。

所以 chart 挂了一个 `post-delete` Hook Job 做完整回收：

```
ServiceAccount / Role / RoleBinding (weight 0) → Job (weight 0)
```

Job 做的事：

1. 等 API 权限就绪（RBAC 有 informer 传播延迟，直接删会全 403）；
2. 按标签兜底删一次 PVC；
3. 逐个 StatefulSet 等 Pod 退出 → 删 `data-<sts>-<序号>` → 复核（最多 30 轮）；
4. 删 `cluster-id` Secret。

四个 Hook 对象都带 `hook-succeeded` 删除策略：Helm 在 Hook 全部执行完（Job 跑到终态）
之后统一删除，既能保证运行期权限在位，又能做到零残留。

关闭 `cleanup.enabled` 后需要手工清理：

```bash
kubectl -n middleware delete pvc -l app.kubernetes.io/instance=kafka
kubectl -n middleware delete secret kafka-cluster-id
```

## 设计要点

**1. 为什么 `podManagementPolicy` 必须是 `Parallel`**

KRaft 用静态仲裁组（`controller.quorum.voters`）时，3 节点里只有 1 个起来是选不出 leader 的，
该 Pod 的端口也就不会开始对外服务。`OrderedReady` 要求 0 号 Pod 先 Ready 才创建 1 号，
于是永远等不到 —— 集群根本建不起来。

代价是滚动更新时全部 Pod 会同时重建。生产做版本升级请先把 `updateStrategy.type`
改成 `OnDelete`，再逐个删 Pod 观察：

```bash
helm upgrade kafka ./charts/kafka -n middleware --set updateStrategy.type=OnDelete
kubectl -n middleware delete pod kafka-broker-2   # 等 Ready 再删下一个
```

**2. 为什么探针用 `tcpSocket` 而不是 exec**

`native` 变体里没有 `bin/kafka-broker-api-versions.sh`（只有 `kafka.Kafka`），
exec 探测在 native 镜像上必然失败。`tcpSocket` 对两个变体行为一致。

代价是只能反映"端口已开始服务"，不能反映"仲裁组是否健康"。需要更严格的存活判定时，
请接外部监控（`kafka.config` 里开 JMX，配 `KAFKA_JMX_PORT`）。

**3. 为什么 `node.id` 和 `advertised.listeners` 要绕一层 shell**

两者都依赖 Pod 序号，Helm 静态渲染不出来。chart 用一层极薄的包装算出这两个值，
然后原样交给镜像自带的 `/etc/kafka/docker/run`：

```bash
ordinal="${POD_NAME##*-}"
export KAFKA_NODE_ID=$(( ordinal + 100 ))
export KAFKA_ADVERTISED_LISTENERS="PLAINTEXT://${POD_NAME}.kafka-headless.ns.svc.cluster.local:9092"
exec /etc/kafka/docker/run
```

刻意不重写镜像里的 setup 逻辑（它要检查 `/opt/kafka/config` 可写、按 `CLUSTER_ID`
格式化存储），重写一遍只会引入偏差。

**4. 为什么 `advertised.listeners` 用 Pod 的 FQDN 而不是 IP**

`controller.quorum.voters` 是**静态**配置，写进配置文件后改不回来。Pod 重建 IP 会变，
用 IP 就等于每次重建都要手工改配置。FQDN 由 headless Service 提供，Pod 重建后名字不变。

**5. 为什么 headless Service 要 `publishNotReadyAddresses: true`**

冷启动时 Pod 还没 Ready（仲裁组没形成），如果 headless 只发布 Ready 的地址，
其它节点永远解析不到它，形成死锁。

**6. `securityContext` 的三个值必须一致**

镜像里运行用户是 `appuser`（优先 UID/GID 1000，被占用时回退为系统自动分配）。
`runAsUser` / `runAsGroup` / `fsGroup` 不一致会导致 PVC 写不进去
（`fsGroup` 负责把 PVC 的属组改成该 GID）。换镜像时请先确认 appuser 的实际 UID。

**7. 为什么不设 `readOnlyRootFilesystem: true`**

官方镜像启动时会把配置写进 `/opt/kafka/config/server.properties`，
根文件系统只读会让 setup 阶段直接失败。

**8. 为什么监听器名字必须等于协议名**

镜像的 `configure` 脚本靠 `advertised.listeners` 里的字符串做判断：
含 `SSL://` 就走证书分支（强制校验 keystore 与口令文件），匹配 `SASL_.*://`
就走 JAAS 分支（强制 `KAFKA_OPTS` 带 `java.security.auth.login.config`）。
自创监听器名字（例如 `CLIENT://` + `CLIENT:SSL`）会让镜像跳过这两段校验，
于是启动时才在 Kafka 内部报一堆难以定位的错。所以 chart 直接把监听器
命名为 `PLAINTEXT` / `SASL_PLAINTEXT` / `SSL` / `SASL_SSL`。

**9. 为什么 TLS 材料要经初始化容器中转**

不是设计偏好，是被镜像与 Kafka 的两条约束夹出来的：`configure` 脚本强制要求
keystore 口令文件存在并把内容塞进 `ssl.keystore.password`，而 Kafka 对 PEM 类型
明确禁止设置该属性。绕不过去，只能把 Helm 生成的 PEM 在 Pod 内转成 PKCS12。
详见「认证与加密 → 为什么 auto 模式要多跑一个初始化容器」。

**10. 每个容器都必须显式声明 requests 与 limits**

chart 里一共三类容器：broker、controller、`secrets-init` 初始化容器，外加卸载清理的
Hook Job —— **每一个**都同时给了 `requests` 与 `limits` 的 `cpu` / `memory` 四项，
`_validate.tpl` 会在渲染阶段强制检查，缺任何一项直接失败（错误信息指明是哪个字段）。

不写会怎样：命名空间若开了 ResourceQuota（要求 `limits.cpu` / `limits.memory` 必填），
缺一项就让 Pod 创建被 API Server 拒绝，而 `helm install --wait` 只会卡到超时，
报错信息里看不出是哪个容器的问题；另外没有 `requests` 的容器被算作 BestEffort，
节点资源紧张时最先被驱逐 —— Kafka 是有状态服务，被驱逐要重放日志，代价很高。

对应的 values 字段：`broker.resources` / `controller.resources` /
`tls.initResources` / `cleanup.resources`。

**11. 堆为什么是 `min(limit × 比例, 绝对上限)`**

`-Xmx` 和 `resources.limits.memory` 是两个互不知情的数字，改一个忘一个就是浪费内存
或被 OOMKill。JDK 10 起 JVM 自己读 cgroup limit（`UseContainerSupport` 默认开启），
所以比例这一级交给 `-XX:MaxRAMPercentage`。

但纯百分比不够：它表达不了"不超过 6 GB"。Kafka 官方给的是 `-Xmx6g`，Confluent 说
"堆不需要超过 6 GB"，Strimzi 默认 50% 且封顶 5 GB —— 三家都指向绝对上限。
limit 32Gi 时 50% 就是 16Gi，页缓存被挤光。所以第二级用 `jvm.maxHeap` 封顶，
触顶后改用 `-Xmx/-Xms` 固定值（也顺带满足官方 `-Xms == -Xmx` 的建议）。

代价是模板里真的要去解析 `8Gi` 这类字符串了（`kafka.memoryToMi`）。这是唯一躲不掉的
地方 —— 而 JVM 又不认 `Gi` 后缀，得再换算成 `m` 下发。

副作用：**limit 变成硬前提**。没有 limit 时 JVM 看到的是宿主机内存，50% 也会撑爆节点
—— 这正好和第 10 点互相咬合，资源校验保证了 limit 一定存在。

**12. 机架感知为什么需要 ClusterRole**

`broker.rack` 必须按 Pod 取不同值，而一个 StatefulSet 的所有 Pod 共用同一份模板，
env 写不进去。唯一正确的做法是启动时读所在 Node 的标签，而 Node 是集群级资源，
只能靠 ClusterRole 授权。chart 只给 `nodes` 的 `get`，且只在显式开启时才创建 ——
不给的话，集群里凭空多一个集群级 RBAC 对象是很容易被安全审计打回的。

## 已知限制

- **只支持 Kafka 4.x**。默认配置里带 `share.coordinator.*`（4.0 新增），
  换成 3.x 镜像会因"未知配置项"启动失败，需要自行从 `kafka.config` 里删掉。
- **认证与加密是"全集群一套"**。`auth.protocol` 同时作用于客户端监听器与
  inter-broker 监听器，不支持"客户端 SASL_SSL、broker 之间 PLAINTEXT"这种混搭。
  需要混搭只能自行用 `kafka.listenerSecurityProtocolMap` + `kafka.extraEnv` 手工拼，
  但那样 SASL/TLS 的自动注入（JAAS、keystore 挂载）就要自己接管。
- **controller 监听器固定 PLAINTEXT**。`CONTROLLER://:9093` 不走 SASL/TLS ——
  它只在集群内网、由 NetworkPolicy 限制在本 release 内，强制加密收益很小，
  却会让控制器选主对证书问题更敏感（证书一错，整个集群失去仲裁）。
- **`certSource=auto` 依赖镜像里的 `openssl`**。因为 PEM 与本镜像的
  `configure` 脚本冲突（详见"为什么 auto 模式要多跑一个初始化容器"），
  初始化容器需要用 `openssl` 把 PEM 转成 PKCS12。镜像缺失时会直接报错，
  可用 `tls.initImage` 指向任意带 openssl 的小镜像。
- **`certSource=auto` 下全部副本共用一张证书**。StatefulSet 的 Pod 模板对全部副本
  是同一份，没法让每个 Pod 引用不同的 Secret 名。要做到一机一证请走 `certSource=existing`。
- **native 变体的 TLS 未经验证**。PKCS12 需要 GraalVM 原生镜像里保留
  `java.security` 的 KeyStore provider；若 native 变体 TLS 握手报 provider 相关错误，
  请先用 `jvm` 变体验证配置，再评估 native 是否可用。
- **SCRAM 密码无法通过 `helm upgrade` 轮换**。用户只在首次格式化存储时种入元数据，
  之后改 values 不生效，必须走 `kafka-configs --alter`。
- **不内置 exporter / UI**。需要监控与可视化请单独部署 kafka-exporter 与 kafka-ui，
  它们通过 `kafka-broker.<ns>.svc:9092` 接入即可。
- **JVM 参数按"角色"统一，不能按 Pod 单独设**。同一角色下所有副本共用一份
  `KAFKA_HEAP_OPTS`（堆值随各自 limit 走，所以规格一致时行为一致）。
  要让个别 Pod 用不同堆参数，只能拆成多个 release 或改 StatefulSet。
- **机架感知只有 `readNodeLabel` 一种自动模式**。它假设所有 broker 都在同一套
  Node 标签体系下；如果集群里只有部分节点打了 zone 标签，没标签的节点上 broker
  会启动失败（这是刻意的，比带着错误 rack 静默跑起来安全）。
- **`metadataVersion` 只能升不能降**。留空时元数据版本跟随镜像，升级 Kafka 版本会
  一起漂移；显式 pin 之后要按「先升版本、再抬元数据版本」两步走，且没有回滚路径。
- **native 变体拿不到任何 JVM 调优**。没有 JVM，`jvm.*` 与 `heapOpts` 全部忽略；
  GraalVM 原生镜像的堆由镜像自身按 cgroup 管理，chart 无法介入。

## 与参考模板的差异

本 chart 参考了 [itboon/kafka-helm](https://github.com/itboon/kafka-helm/tree/main/charts/kafka-ha)
与 [stefanjay/kafka-kraft-on-k8s](https://github.com/stefanjay/kafka-kraft-on-k8s/tree/master/charts/kafka-kraft-on-k8s)
的 KRaft 结构（controller/broker 角色拆分、`CLUSTER_ID`、静态 voters、PVC 布局），
但在配置注入方式上做了不同选择：

| 项 | itboon / stefanjay | 本 chart |
| --- | --- | --- |
| 配置来源 | 自研 entrypoint 拼 `server.properties` / ConfigMap | 官方镜像的 `KAFKA_*` 环境变量约定 |
| 与镜像的关系 | 依赖镜像里存在 `/opt/kafka`、特定脚本路径 | 只用镜像自带的 `/etc/kafka/docker/run`，与官方 apache/kafka 镜像完全兼容 |
| 存储格式化 | entrypoint 里自己调 `kafka-storage.sh format` | 交给镜像的 `KafkaDockerWrapper setup`（幂等，已格式化会跳过） |
| 校验 | 无 | values.schema.json + _validate.tpl 双层 |
| 卸载 | 需手工删 PVC | post-delete Hook 自动回收 |

好处是换镜像（jvm ↔ native ↔ 官方 apache/kafka）不用改模板；代价是配置项必须能表达成
环境变量（Kafka 的配置键都是点号分隔，映射到 `_` 不会有歧义）。
