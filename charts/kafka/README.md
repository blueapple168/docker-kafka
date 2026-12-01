# kafka

Apache Kafka 的 Helm chart，面向国产信创环境（统信 UOS Server 20 / 银河麒麟），
基于 **KRaft 模式**（无 ZooKeeper，Kafka 4.x 已彻底移除 ZooKeeper 支持）。

一份 chart 支持两种部署形态：

| 形态 | 结构 | Pod 数（默认） | 适用场景 |
| --- | --- | --- | --- |
| `combined` | broker 与 controller 合设 | 3 | 测试、开发、中小规模集群 |
| `separated` | controller 仲裁组 + broker 分离 | 3 + 3 | 生产环境，可分别扩缩容与资源隔离 |

镜像**完全可替换**：`image.registry` / `repository` / `variant` / `tag` / `digest`
都能覆盖，换成内网私有仓库里任意一份「沿用官方 apache/kafka 4.x docker 目录结构」的镜像即可。

## 基础镜像

默认指向 [docker-kafka](https://github.com/blueapple168/docker-kafka) 里由 CI 构建的国产化镜像：

| 变体 | 镜像 tag | 内容 |
| --- | --- | --- |
| `jvm` | `4.4.0-uos` | 统信 UOS Server 20 1070a + Temurin JRE 25 + Kafka 4.4.0（含完整 `bin/*.sh` 工具） |
| `native` | `4.4.0-native-uos` | 统信 UOS Server 20 1070a + GraalVM AOT 原生二进制（无 JVM，启动快、内存占用低） |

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

# 3) 指定密码无关，但可以指定集群 ID / 存储 / 镜像仓库
helm install kafka ./charts/kafka -n middleware --create-namespace \
  --set clusterId=5L6g3nShT-eMCtK--X86sw \
  --set image.registry=mcr.dev.mop.cnpc:8443 \
  --set image.repository=library/kafka \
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
  registry: ghcr.io              # 留空则直接用 repository
  repository: blueapple168/kafka
  variant: jvm                   # jvm | native
  tag: ""                        # 留空 → <appVersion>-uos / <appVersion>-native-uos
  digest: ""                     # 填了就忽略 tag，形如 sha256:...
```

几个常见组合：

```bash
# 换成内网仓库（保持 UOS 镜像）
--set image.registry=mcr.dev.mop.cnpc:8443 --set image.repository=library/kafka

# 换成 native 变体（启动更快、内存占用更低，但没有 bin/*.sh 工具脚本）
--set image.variant=native

# 锁定到某个历史版本
--set image.tag=4.3.2-uos

# 锁定到不可变 digest（tag 被覆盖推送也能保证拉到同一份镜像）
--set image.digest=sha256:...
```

替换镜像的前提：镜像必须沿用官方目录结构（`/etc/kafka/docker/run` + `KAFKA_*` 环境变量 +
`CLUSTER_ID`）。Bitnami 的 kafka 镜像目录结构不同（`/opt/bitnami/kafka`、`KAFKA_CFG_*`），
**不能直接替换**。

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
| `default.replication.factor` | `min(3, broker 副本数)` |
| `min.insync.replicas` | `min(2, broker 副本数)` |
| `offsets.topic.replication.factor` | `min(3, broker 副本数)` |
| `transaction.state.log.replication.factor` | `min(3, broker 副本数)` |
| `transaction.state.log.min.isr` | `min(2, broker 副本数)` |
| `share.coordinator.state.topic.replication.factor` | `min(3, broker 副本数)` |
| `share.coordinator.state.topic.min.isr` | `min(2, broker 副本数)` |

`node.id`、`advertised.listeners`、`listeners`、`controller.quorum.voters`、`CLUSTER_ID`
由 chart 托管，不要在 `kafka.config` 里覆盖。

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
| `image.registry` | `ghcr.io` | 镜像仓库，留空则直接用 repository |
| `image.repository` | `blueapple168/kafka` | 镜像名 |
| `image.variant` | `jvm` | `jvm` / `native` |
| `image.tag` | `""` | 留空按 appVersion + variant 推导 |
| `image.digest` | `""` | 填了就忽略 tag |
| `kafka.brokerPort` | `9092` | 客户端端口 |
| `kafka.controllerPort` | `9093` | 仲裁端口，仅集群内部 |
| `kafka.externalPort` | `9094` | 外部访问端口 |
| `kafka.logDirs` | `/var/lib/kafka/data` | 数据目录（同时是 PVC 挂载点） |
| `kafka.config` | `{}` | 任意 Kafka 配置，键用原始配置名 |
| `kafka.extraEnv` | `[]` | 额外环境变量（两种角色都会带上） |
| `controller.replicaCount` | `3` | controller 副本数，必须奇数 |
| `controller.nodeIdBase` | `0` | controller 的 node.id 起始值 |
| `controller.heapOpts` | `-Xmx1g -Xms1g` | controller 堆参数（native 忽略） |
| `controller.persistence.size` | `10Gi` | controller 单节点容量 |
| `broker.replicaCount` | `3` | broker 副本数（combined 模式下即 Pod 总数） |
| `broker.nodeIdBase` | `100` | broker 的 node.id 起始值 |
| `broker.heapOpts` | `-Xmx2g -Xms2g` | broker 堆参数（native 忽略） |
| `broker.persistence.size` | `50Gi` | broker 单节点容量 |
| `broker.service.port` | `9092` | 引导 Service 端口 |
| `broker.external.enabled` | `false` | 开启集群外访问 |
| `podSecurityContext.*` | `1000` | 运行用户 / 组 / fsGroup，须与镜像 appuser 一致 |
| `podAntiAffinity.enabled` | `true` | 副本尽量分散到不同宿主机 |
| `podDisruptionBudget.enabled` | `false` | 节点维护时保护可用性 |
| `networkPolicy.enabled` | `false` | controller 端口永远只放行本 release |
| `podManagementPolicy` | `Parallel` | KRaft 冷启动必需，非必要不要改 |
| `updateStrategy.type` | `RollingUpdate` | 生产升级建议临时改 `OnDelete` |
| `cleanup.enabled` | `true` | 卸载时自动回收 PVC 与 cluster-id Secret |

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

## 已知限制

- **只支持 Kafka 4.x**。默认配置里带 `share.coordinator.*`（4.0 新增），
  换成 3.x 镜像会因"未知配置项"启动失败，需要自行从 `kafka.config` 里删掉。
- **SASL / TLS 未表单化**。要开加密需自行挂证书并打开对应监听器：

  ```yaml
  extraVolumes:
    - name: kafka-secrets
      secret:
        secretName: kafka-tls
  extraVolumeMounts:
    - name: kafka-secrets
      mountPath: /etc/kafka/secrets
      readOnly: true
  kafka:
    listenerSecurityProtocolMap: "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT,SSL:SSL,SASL_SSL:SASL_SSL"
    extraEnv:
      - name: KAFKA_SSL_KEYSTORE_FILENAME
        value: kafka.server.keystore.jks
      # …其余 keystore / truststore / credentials 变量
  ```

- **不内置 exporter / UI**。需要监控与可视化请单独部署 kafka-exporter 与 kafka-ui，
  它们通过 `kafka-broker.<ns>.svc:9092` 接入即可。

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
