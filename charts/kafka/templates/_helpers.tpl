{{/* ---------------------------------------------------------------------------
  名称与标签
--------------------------------------------------------------------------- */}}
{{- define "kafka.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "kafka.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "kafka.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "kafka.selectorLabels" -}}
app.kubernetes.io/name: {{ include "kafka.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "kafka.labels" -}}
helm.sh/chart: {{ include "kafka.chart" . }}
{{ include "kafka.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  部署形态
  isCombined → "true" / ""（空串，便于直接当布尔用）
  mode 只接受 combined / separated，schema 里已做枚举校验；
  这里对未知值一律按 combined 处理，避免拼错时静默降级成「少了一半 Pod」。
--------------------------------------------------------------------------- */}}
{{- define "kafka.isCombined" -}}
{{- if eq (toString .Values.mode) "separated" -}}{{- else -}}true{{- end -}}
{{- end -}}

{{- define "kafka.brokerCount" -}}
{{- int .Values.broker.replicaCount -}}
{{- end -}}

{{/* controller 数量：combined 模式下由 broker 的 Pod 兼任 */}}
{{- define "kafka.controllerCount" -}}
{{- if include "kafka.isCombined" . -}}
{{- int .Values.broker.replicaCount -}}
{{- else -}}
{{- int .Values.controller.replicaCount -}}
{{- end -}}
{{- end -}}

{{/* controller 角色的 node.id 起始值：combined 模式复用 broker 的基数 */}}
{{- define "kafka.controllerNodeIdBase" -}}
{{- if include "kafka.isCombined" . -}}
{{- int .Values.broker.nodeIdBase -}}
{{- else -}}
{{- int .Values.controller.nodeIdBase -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  资源名称
  combined  ：STS=kafka            Pod=kafka-0..n      headless=kafka-headless
  separated ：STS=kafka-broker     Pod=kafka-broker-0.. headless=kafka-broker-headless
              STS=kafka-controller Pod=kafka-controller-0.. headless=kafka-controller-headless
--------------------------------------------------------------------------- */}}
{{- define "kafka.brokerStsName" -}}
{{- if include "kafka.isCombined" . -}}
{{- include "kafka.fullname" . -}}
{{- else -}}
{{- printf "%s-broker" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "kafka.brokerHeadlessName" -}}
{{- if include "kafka.isCombined" . -}}
{{- printf "%s-headless" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-broker-headless" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "kafka.controllerStsName" -}}
{{- printf "%s-controller" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "kafka.controllerHeadlessName" -}}
{{- if include "kafka.isCombined" . -}}
{{- include "kafka.brokerHeadlessName" . -}}
{{- else -}}
{{- printf "%s-controller-headless" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "kafka.brokerServiceName" -}}
{{- printf "%s-broker" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "kafka.clusterIdSecretName" -}}
{{- printf "%s-cluster-id" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  镜像
--------------------------------------------------------------------------- */}}
{{- define "kafka.imageTag" -}}
{{- if .Values.image.tag -}}
{{- .Values.image.tag -}}
{{- else if eq (toString .Values.image.variant) "native" -}}
{{- printf "%s-native-uos" .Chart.AppVersion -}}
{{- else -}}
{{- printf "%s-uos" .Chart.AppVersion -}}
{{- end -}}
{{- end -}}

{{- define "kafka.image" -}}
{{- $repo := .Values.image.repository -}}
{{- if .Values.image.registry -}}
{{- $repo = printf "%s/%s" .Values.image.registry .Values.image.repository -}}
{{- end -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" $repo .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" $repo (include "kafka.imageTag" .) -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  JVM 参数

  堆大小从容器 limit 推导，不写死 -Xmx，但**有绝对上限**。

  为什么不只用百分比：
  Kafka 官方（kafka.apache.org/44/operations/java-version）给的是
  "-Xmx6g -Xms6g"，Confluent 生产指南说"堆不需要超过 6GB，32GB 机器上文件
  系统缓存可达 28-30GB"，Strimzi 的默认值是"可用内存的 50%，上限 5GB"。
  三家一致：堆有绝对上限，剩下的全留给 OS 页缓存。
  而 -XX:MaxRAMPercentage 表达不了"不超过 6GB"——limit 32Gi 时 50% 就是 16Gi。
  所以这里做 min(百分比 × limit, maxHeap)：没触顶用百分比，触顶改用
  -Xmx/-Xms 固定值（这也是官方 -Xms == -Xmx 的写法）。

  - JVM（JDK 10+，本镜像为 Temurin 25）默认开启 UseContainerSupport，自己读
    cgroup 的 memory limit，所以百分比天然跟着 resources.limits.memory 走。
  - 也正因为如此 limits.memory 必须存在：没有 limit 时 JVM 按宿主机内存算
    百分比，堆会撑爆节点。这条由 _validate.tpl 的资源校验兜底。
  - native 变体没有 JVM（GraalVM AOT 二进制），这里一律不注入。

  为什么还要显式给 performanceOpts：
  镜像的 docker/jvm/launch 在 exec kafka-server-start.sh 之前，总会把
  KAFKA_JVM_PERFORMANCE_OPTS 拼成 "<原值> -XX:SharedArchiveFile=..."，变量
  因此永远非空；而 bin/kafka-run-class.sh 只在它为空时才套用自带的默认值，
  默认值实际被静默丢掉了。这里按官方 java-version 页的基线显式写全。
--------------------------------------------------------------------------- */}}
{{- define "kafka.imageVariant" -}}
{{- .Values.image.variant | default "jvm" -}}
{{- end -}}

{{/*
  Kubernetes 内存数量 → MiB 整数。
  支持 8Gi / 8192Mi / 512Ki / 8G / 8000M / 纯字节数；无法识别返回 0。
  只用于"要不要触顶"这一个比较，精度要求不高（向下取整）。
*/}}
{{- define "kafka.memoryToMi" -}}
{{- $s := toString . | trim -}}
{{- $num := regexFind "^[0-9]+(\\.[0-9]+)?" $s -}}
{{- $suf := regexFind "[A-Za-z]+$" $s -}}
{{- $mul := 0.0 -}}
{{- if eq $suf "" -}}
{{- $mul = 0.00000095367431640625 -}}
{{- else if eq $suf "Ki" -}}
{{- $mul = 0.0009765625 -}}
{{- else if eq $suf "Mi" -}}
{{- $mul = 1.0 -}}
{{- else if eq $suf "Gi" -}}
{{- $mul = 1024.0 -}}
{{- else if eq $suf "Ti" -}}
{{- $mul = 1048576.0 -}}
{{- else if eq $suf "k" -}}
{{- $mul = 0.00095367431640625 -}}
{{- else if eq $suf "M" -}}
{{- $mul = 0.95367431640625 -}}
{{- else if eq $suf "G" -}}
{{- $mul = 953.67431640625 -}}
{{- else if eq $suf "T" -}}
{{- $mul = 953674.31640625 -}}
{{- end -}}
{{- int (mulf (float64 $num) $mul) -}}
{{- end -}}

{{/*
  堆参数。
  参数：ctx = 根上下文，heapOpts = 该角色的覆盖项，limit = 该角色的内存 limit。
  优先级：heapOpts（逃生口）> min(百分比 × limit, maxHeap) > 纯百分比。
*/}}
{{- define "kafka.jvmHeapOpts" -}}
{{- if eq (include "kafka.imageVariant" .ctx) "jvm" -}}
{{- if .heapOpts -}}
{{- .heapOpts -}}
{{- else -}}
{{- $c := .ctx -}}
{{- $pct := float64 $c.Values.jvm.maxRAMPercentage -}}
{{- $limMi := int (include "kafka.memoryToMi" (toString .limit)) -}}
{{- $capMi := 0 -}}
{{- if $c.Values.jvm.maxHeap -}}
{{- $capMi = int (include "kafka.memoryToMi" (toString $c.Values.jvm.maxHeap)) -}}
{{- end -}}
{{- $byPct := int (mulf (float64 $limMi) (divf $pct 100.0)) -}}
{{- $o := list "-XX:+UseContainerSupport" -}}
{{- if and (gt $capMi 0) (gt $byPct $capMi) -}}
{{- $o = append $o (printf "-Xmx%dm" $capMi) -}}
{{- $o = append $o (printf "-Xms%dm" $capMi) -}}
{{- else -}}
{{- $o = append $o (printf "-XX:MaxRAMPercentage=%.1f" $pct) -}}
{{- $o = append $o (printf "-XX:InitialRAMPercentage=%.1f" (float64 $c.Values.jvm.initialRAMPercentage)) -}}
{{- end -}}
{{- if $c.Values.jvm.exitOnOutOfMemoryError -}}
{{- $o = append $o "-XX:+ExitOnOutOfMemoryError" -}}
{{- end -}}
{{- join " " $o -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "kafka.jvmPerformanceOpts" -}}
{{- if eq (include "kafka.imageVariant" .) "jvm" -}}
{{- $o := list .Values.jvm.performanceOpts .Values.jvm.extraOpts -}}
{{- $o | compact | join " " -}}
{{- end -}}
{{- end -}}

{{/* 渲染成 Pod env 片段；broker 与 controller 各传各的 heapOpts 与 limit */}}
{{- define "kafka.jvmEnv" -}}
{{- if eq (include "kafka.imageVariant" .ctx) "jvm" }}
- name: KAFKA_HEAP_OPTS
  value: {{ include "kafka.jvmHeapOpts" . | quote }}
- name: KAFKA_JVM_PERFORMANCE_OPTS
  value: {{ include "kafka.jvmPerformanceOpts" .ctx | quote }}
{{- end }}
{{- end -}}

{{/*
  metadata.version 的独立 env。
  刻意不放进 kafka.configEnv：那份配置只注入 broker，而 KRaft 下元数据版本是
  由 controller 在首次初始化元数据日志时决定的，只给 broker 设等于没设。
*/}}
{{- define "kafka.metadataVersionEnv" -}}
{{- if .Values.kafka.metadataVersion }}
- name: KAFKA_METADATA_VERSION
  value: {{ .Values.kafka.metadataVersion | quote }}
{{- end }}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  机架感知（rack awareness）

  两件事必须分开看：
  1) 拓扑打散（topologySpreadConstraints）—— 保证 broker / controller 落到
     不同可用区。这只解决"挂一个区不会全挂"的可用性问题，**不改变 Kafka 的
     副本摆放**：broker.rack 没设时，Kafka 认为所有节点在同一机架，一个分区
     的多个副本仍可能挤在同一个区，那个区一挂就丢数据。
  2) broker.rack —— 才是让 Kafka 把副本跨机架摆的关键。

  难点在于一个 StatefulSet 的所有 Pod 共用同一份模板，env 值没法按 Pod 变。
  唯一正确的做法是在启动时读所在 Node 的标签：这需要 ClusterRole(nodes get)，
  所以 rackAwareness.readNodeLabel 默认关闭，由使用者显式开启。
--------------------------------------------------------------------------- */}}
{{- define "kafka.rackSpread" -}}
maxSkew: 1
topologyKey: {{ .ctx.Values.rackAwareness.topologyKey }}
whenUnsatisfiable: {{ .ctx.Values.rackAwareness.whenUnsatisfiable | default "DoNotSchedule" }}
labelSelector:
  matchLabels:
    app.kubernetes.io/name: {{ include "kafka.name" .ctx }}
    app.kubernetes.io/instance: {{ .ctx.Release.Name }}
    app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{- define "kafka.rackEnv" -}}
{{- if and .Values.rackAwareness.topologyKey .Values.rackAwareness.readNodeLabel }}
- name: POD_NODE
  valueFrom:
    fieldRef:
      apiVersion: v1
      fieldPath: spec.nodeName
- name: RACK_TOPOLOGY_KEY
  value: {{ .Values.rackAwareness.topologyKey | quote }}
{{- end }}
{{- end -}}

{{- define "kafka.rackNodeReaderName" -}}
{{- printf "%s-node-reader" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  ServiceAccount 名称
--------------------------------------------------------------------------- */}}
{{- define "kafka.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "kafka.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  镜像拉取凭证

  values.image.pullSecrets 显式给了就用；
  否则从 release 使用的 ServiceAccount 上继承（平台一般把 harbor 凭证挂在
  命名空间的 default SA 上，直接读出来复制到 Pod spec 与清理 Hook 的 SA 上，
  这样自建 SA 的 Hook Job 也能拉得动私有仓库镜像）。
--------------------------------------------------------------------------- */}}
{{- define "kafka.pullSecrets" -}}
{{- if .Values.image.pullSecrets -}}
{{- toYaml .Values.image.pullSecrets -}}
{{- else -}}
{{- $sa := lookup "v1" "ServiceAccount" .Release.Namespace (include "kafka.serviceAccountName" .) -}}
{{- if and $sa $sa.imagePullSecrets -}}
{{- toYaml $sa.imagePullSecrets -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  KRaft 集群 ID

  取值优先级：
    1) values.clusterId 显式指定
    2) 已存在的 Secret <fullname>-cluster-id 里的值（保证 helm upgrade 不变）
    3) 随机生成 22 位字母数字串

  第 3 步为什么用 randAlphaNum 22 就够了：
    Kafka 的 Uuid.fromString 要求「长度为 22 的 base64url 字符串」，
    22 个字符 × 6 bit = 132 bit，按 base64 解码正好得到 16 字节（末尾 4 bit 丢弃）。
    base64url 的字符集是 A-Za-z0-9-_，而 randAlphaNum 只产出 A-Za-z0-9 —— 是其子集，
    因此一定能被正确解码，不会出现 "Expected a base64-encoded UUID" 的启动错误。
--------------------------------------------------------------------------- */}}
{{- define "kafka.clusterId" -}}
{{- $v := .Values.clusterId -}}
{{- if $v -}}
{{- $v -}}
{{- else -}}
{{- $existing := lookup "v1" "Secret" .Release.Namespace (include "kafka.clusterIdSecretName" .) -}}
{{- if and $existing $existing.data (hasKey $existing.data "cluster-id") -}}
{{- index $existing.data "cluster-id" | b64dec -}}
{{- else -}}
{{- randAlphaNum 22 -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  controller.quorum.voters

  KRaft 静态仲裁组：<node.id>@<pod FQDN>:<controller 端口>，逗号分隔。
  必须用 Pod 的 FQDN 而不是 IP —— Pod 重建后 IP 会变，静态配置改不回来。
  combined 模式下 controller 与 broker 同 Pod，voters 指向 broker 的 Pod。
--------------------------------------------------------------------------- */}}
{{- define "kafka.controllerQuorumVoters" -}}
{{- $ns := .Release.Namespace -}}
{{- $dom := .Values.clusterDomain -}}
{{- $port := int .Values.kafka.controllerPort -}}
{{- $base := int (include "kafka.controllerNodeIdBase" .) -}}
{{- $list := list -}}
{{- if include "kafka.isCombined" . -}}
{{- $fullname := include "kafka.fullname" . -}}
{{- $svc := include "kafka.brokerHeadlessName" . -}}
{{- range $i := until (int .Values.broker.replicaCount) -}}
{{- $list = append $list (printf "%d@%s-%d.%s.%s.svc.%s:%d" (add $base $i) $fullname $i $svc $ns $dom $port) -}}
{{- end -}}
{{- else -}}
{{- $sts := include "kafka.controllerStsName" . -}}
{{- $svc := include "kafka.controllerHeadlessName" . -}}
{{- range $i := until (int .Values.controller.replicaCount) -}}
{{- $list = append $list (printf "%d@%s-%d.%s.%s.svc.%s:%d" (add $base $i) $sts $i $svc $ns $dom $port) -}}
{{- end -}}
{{- end -}}
{{- join "," $list -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  监听器字符串
--------------------------------------------------------------------------- */}}
{{- define "kafka.brokerListeners" -}}
{{- $p := include "kafka.protocol" . -}}
{{- $out := printf "%s://:%d" $p (int .Values.kafka.brokerPort) -}}
{{- if include "kafka.isCombined" . -}}
{{- $out = printf "%s://:%d,CONTROLLER://:%d" $p (int .Values.kafka.brokerPort) (int .Values.kafka.controllerPort) -}}
{{- end -}}
{{- if .Values.broker.external.enabled -}}
{{- $out = printf "%s,EXTERNAL://:%d" $out (int .Values.kafka.externalPort) -}}
{{- end -}}
{{- $out -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  安全协议

  auth.protocol 同时决定「监听器名字」和「安全协议」——
  官方镜像的 configure 脚本靠 advertised.listeners 里的字符串做判断
  （含 "SSL://" 走证书分支，匹配 SASL_.*:// 走 JAAS 分支），
  所以监听器名字必须就叫 PLAINTEXT / SASL_PLAINTEXT / SSL / SASL_SSL，
  不能自创名字（自创会让镜像跳过证书与 JAAS 的必填校验）。
--------------------------------------------------------------------------- */}}
{{- define "kafka.protocol" -}}
{{- $p := toString .Values.auth.protocol | upper -}}
{{- if not (has $p (list "PLAINTEXT" "SASL_PLAINTEXT" "SSL" "SASL_SSL")) -}}
{{- $p = "PLAINTEXT" -}}
{{- end -}}
{{- $p -}}
{{- end -}}

{{/* "true" / "" —— 便于直接当布尔用 */}}
{{- define "kafka.isSasl" -}}
{{- if hasPrefix "SASL_" (include "kafka.protocol" .) -}}true{{- end -}}
{{- end -}}

{{- define "kafka.isTls" -}}
{{- if hasSuffix "SSL" (include "kafka.protocol" .) -}}true{{- end -}}
{{- end -}}

{{/* SASL 机制归一化：只认三种，拼错一律回落 SCRAM-SHA-512 并由 _validate 报错 */}}
{{- define "kafka.saslMechanism" -}}
{{- $m := upper (toString .Values.auth.sasl.mechanism) -}}
{{- if not (has $m (list "PLAIN" "SCRAM-SHA-256" "SCRAM-SHA-512")) -}}
{{- $m = "SCRAM-SHA-512" -}}
{{- end -}}
{{- $m -}}
{{- end -}}

{{/*
  是否需要注入 SCRAM 引导参数
  PLAIN 的用户就写在 JAAS 里，不需要往元数据里种；SCRAM 必须种。
*/}}
{{- define "kafka.needsScramBootstrap" -}}
{{- if and (include "kafka.isSasl" .) (ne (include "kafka.saslMechanism" .) "PLAIN") -}}true{{- end -}}
{{- end -}}

{{/*
  super.users
  inter-broker 账号必须在内 —— 否则开了 ACL 之后 broker 自己都读写不了集群元数据。
  格式是分号分隔的 "User:name"，Kafka 不接受逗号。
*/}}
{{- define "kafka.superUsers" -}}
{{- $list := list -}}
{{- $ib := toString .Values.auth.sasl.interBrokerUsername -}}
{{- if $ib -}}
{{- $list = append $list (printf "User:%s" $ib) -}}
{{- end -}}
{{- range $u := .Values.auth.sasl.users -}}
{{- if $u.superUser -}}
{{- $list = append $list (printf "User:%s" (toString $u.username)) -}}
{{- end -}}
{{- end -}}
{{- range $s := (default list .Values.auth.authorization.superUsers) -}}
{{- $list = append $list (printf "User:%s" (toString $s)) -}}
{{- end -}}
{{- join ";" (uniq $list) -}}
{{- end -}}

{{/*
  随机密码：20 位，且保证至少含一个特殊字符

  为什么不用 randAlphaNum 20：它只产出字母数字，凑不出特殊字符，
  而"密码必须含特殊字符"是等保测评的常规要求，靠运气满足不了。

  特殊字符集刻意收窄到 ! @ # % ^ & * + - _ ——
  逗号、方括号、等号、双引号、空白都不能出现，它们会破坏
  STORAGE_FORMAT_ARGS 的参数切分、--add-scram 的 [name=..,password=..]
  解析，或 JAAS 里的 password=".."。
*/}}
{{- define "kafka.randomPassword" -}}
{{- $specials := list "!" "@" "#" "%" "^" "&" "*" "+" "-" "_" -}}
{{- $i := mod (atoi (randNumeric 4)) (len $specials) -}}
{{- printf "%s%s%s" (randAlphaNum 12) (index $specials $i) (randAlphaNum 7) -}}
{{- end -}}

{{/*
  是否仍在使用 chart 内置的初始密码（供 NOTES 提示用）

  这里的三个字符串必须与 values.yaml 里 auth.sasl.* 的默认值保持一致。
  改默认值的时候两处一起改，否则 NOTES 会漏报。
*/}}
{{- define "kafka.usingDefaultPassword" -}}
{{- $defaults := list "Kafka@Broker2026#Aa1" "Kafka@Admin2026#Aa12" "Kafka@App2026#Aa1234" -}}
{{- $hit := false -}}
{{- if has (toString .Values.auth.sasl.interBrokerPassword) $defaults -}}
{{- $hit = true -}}
{{- end -}}
{{- range $u := .Values.auth.sasl.users -}}
{{- if has (toString $u.password) $defaults -}}
{{- $hit = true -}}
{{- end -}}
{{- end -}}
{{- if $hit -}}true{{- end -}}
{{- end -}}

{{/* 监听器名字与安全协议映射：留空则按 auth.protocol 派生 */}}
{{- define "kafka.listenerProtocolMap" -}}
{{- if .Values.kafka.listenerSecurityProtocolMap -}}
{{- .Values.kafka.listenerSecurityProtocolMap -}}
{{- else -}}
{{- $p := include "kafka.protocol" . -}}
{{- printf "CONTROLLER:PLAINTEXT,%s:%s,EXTERNAL:%s" $p $p $p -}}
{{- end -}}
{{- end -}}

{{- define "kafka.interBrokerListenerName" -}}
{{- if .Values.kafka.interBrokerListenerName -}}
{{- .Values.kafka.interBrokerListenerName -}}
{{- else -}}
{{- include "kafka.protocol" . -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  认证相关资源名
--------------------------------------------------------------------------- */}}
{{- define "kafka.authSecretName" -}}
{{- if .Values.auth.existingSecret -}}
{{- .Values.auth.existingSecret -}}
{{- else -}}
{{- printf "%s-auth" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "kafka.tlsCaSecretName" -}}
{{- printf "%s-tls-ca" (include "kafka.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* 入参：dict "ctx" $ "role" "broker|controller" */}}
{{- define "kafka.tlsSecretName" -}}
{{- if .ctx.Values.tls.existingSecret -}}
{{- .ctx.Values.tls.existingSecret -}}
{{- else -}}
{{- printf "%s-tls-%s" (include "kafka.fullname" .ctx) .role | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  TLS 证书参数

  certSource=auto      → chart 用 Helm 内置的 genCA/genSignedCert 生成 PEM 证书，
                         一个角色一张证书（SAN 通配该角色全部 Pod 的 FQDN），
                         再由初始化容器转成 PKCS12 落到 /etc/kafka/secrets。
  certSource=existing  → 用户自备 Secret，文件名/类型全部按 values 指定，
                         默认值沿用官方镜像的 PKCS12 约定。
--------------------------------------------------------------------------- */}}
{{- define "kafka.tlsAuto" -}}
{{- if ne (toString .Values.tls.certSource) "existing" -}}true{{- end -}}
{{- end -}}

{{- /* auto 模式最终交给 broker 的是初始化容器转出来的 PKCS12，不是 PEM */ -}}
{{- define "kafka.tlsKeystoreType" -}}
{{- if include "kafka.tlsAuto" . -}}PKCS12{{- else -}}{{ .Values.tls.keystoreType }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsTruststoreType" -}}
{{- if include "kafka.tlsAuto" . -}}PKCS12{{- else -}}{{ .Values.tls.truststoreType }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsKeystoreFilename" -}}
{{- if include "kafka.tlsAuto" . -}}keystore.p12{{- else -}}{{ .Values.tls.keystoreFilename }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsTruststoreFilename" -}}
{{- if include "kafka.tlsAuto" . -}}truststore.p12{{- else -}}{{ .Values.tls.truststoreFilename }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsKeyCredentialsFile" -}}
{{- if include "kafka.tlsAuto" . -}}keystore.creds{{- else -}}{{ .Values.tls.keyCredentialsFile }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsKeystoreCredentialsFile" -}}
{{- if include "kafka.tlsAuto" . -}}keystore.creds{{- else -}}{{ .Values.tls.keystoreCredentialsFile }}{{- end -}}
{{- end -}}

{{- define "kafka.tlsTruststoreCredentialsFile" -}}
{{- if include "kafka.tlsAuto" . -}}truststore.creds{{- else -}}{{ .Values.tls.truststoreCredentialsFile }}{{- end -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  server.properties 默认值 → KAFKA_* 环境变量

  这些键依赖 broker 副本数，写死在镜像里必然不对（镜像默认全部是 1，
  3 broker 集群用 RF=1 建内部主题，等于把容错能力白白丢掉）。
  用户在 kafka.config 里显式给了值就以用户为准（merge 的 dst 优先）。
--------------------------------------------------------------------------- */}}
{{- define "kafka.configEnv" -}}
{{- $count := int (include "kafka.brokerCount" .) -}}
{{- $rf := min 3 $count -}}
{{- $isr := min 2 $count -}}
{{- $defaults := dict
      "num.partitions" "3"
      "auto.create.topics.enable" "false"
      "default.replication.factor" (toString $rf)
      "min.insync.replicas" (toString $isr)
      "offsets.topic.replication.factor" (toString $rf)
      "transaction.state.log.replication.factor" (toString $rf)
      "transaction.state.log.min.isr" (toString $isr)
      "share.coordinator.state.topic.replication.factor" (toString $rf)
      "share.coordinator.state.topic.min.isr" (toString $isr)
-}}
{{- $cfg := merge (deepCopy (.Values.kafka.config | default dict)) $defaults -}}
{{- $lines := list -}}
{{- range $k, $v := $cfg -}}
{{- $lines = append $lines (printf "- name: KAFKA_%s\n  value: %s" ($k | upper | replace "." "_") (toString $v | quote)) -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end -}}

{{/* ---------------------------------------------------------------------------
  StorageClass 自动探测（broker / controller 各一套，入参是各自的 persistence 段）

  取值优先级：
    1) persistence.storageClass 显式指定（"-" 表示 storageClassName: ""，即不指定）
    2) 集群里带 is-default-class=true 注解的 StorageClass
    3) 按 persistence.autoDetect.prefer 里的子串顺序，匹配第一个 StorageClass 名
    4) 名称排序后的第一个 StorageClass
    5) 都没有 → 空字符串（回落到集群默认行为）

  注意：helm template / --dry-run（无集群连接）时 lookup 返回空，
  此时只能走 1) 或回落到空字符串，属预期行为。
--------------------------------------------------------------------------- */}}
{{- define "kafka.storageClass" -}}
{{- $p := .persistence -}}
{{- $explicit := $p.storageClass | default "" -}}
{{- if $explicit -}}
{{- $explicit -}}
{{- else if not $p.autoDetect.enabled -}}
{{- "" -}}
{{- else -}}
{{- $list := lookup "storage.k8s.io/v1" "StorageClass" "" "" -}}
{{- $names := list -}}
{{- $default := "" -}}
{{- if and $list $list.items -}}
{{- range $sc := $list.items -}}
{{- $names = append $names $sc.metadata.name -}}
{{- $ann := default (dict) $sc.metadata.annotations -}}
{{- if eq (index $ann "storageclass.kubernetes.io/is-default-class" | default "") "true" -}}
{{- $default = $sc.metadata.name -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $picked := "" -}}
{{- if $default -}}
{{- $picked = $default -}}
{{- else if $names -}}
{{- $sorted := sortAlpha $names -}}
{{- range $pat := $p.autoDetect.prefer -}}
{{- if not $picked -}}
{{- range $n := $sorted -}}
{{- if and (not $picked) (contains $pat $n) -}}
{{- $picked = $n -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not $picked -}}
{{- $picked = first $sorted -}}
{{- end -}}
{{- end -}}
{{- $picked -}}
{{- end -}}
{{- end -}}

{{/* 给 NOTES 用：返回「实际选中的 SC + 来源说明」 */}}
{{- define "kafka.storageClassDesc" -}}
{{- $p := .persistence -}}
{{- $explicit := $p.storageClass | default "" -}}
{{- $sc := include "kafka.storageClass" (dict "persistence" $p) -}}
{{- if eq $explicit "-" -}}
{{- "显式置空（storageClassName: \"\"）" -}}
{{- else if $explicit -}}
{{- printf "%s（values 显式指定）" $sc -}}
{{- else if $sc -}}
{{- printf "%s（自动探测）" $sc -}}
{{- else -}}
{{- "未指定（集群无 StorageClass 或 helm template 离线渲染）" -}}
{{- end -}}
{{- end -}}

{{/* ===========================================================================
  认证与加密：broker 侧的环境变量 / 卷 / 挂载 / 初始化容器

  只有 broker 需要这些。controller 的 CONTROLLER 监听器固定 PLAINTEXT，
  既不需要 keystore 也不需要 JAAS —— 它只走集群内网，且被 NetworkPolicy
  限制在本 release 内。

  这里统一用 list + append + join 拼 YAML 片段，而不是写一大段模板再 nindent：
  片段首行必须正好是 "- name:"，否则调用方 nindent 出来的缩进会错位。
=========================================================================== */}}
{{- define "kafka.brokerSecurityEnv" -}}
{{- $lines := list -}}
{{- if include "kafka.isSasl" . -}}
{{- $m := include "kafka.saslMechanism" . -}}
{{- $lines = append $lines (printf "- name: KAFKA_SASL_ENABLED_MECHANISMS\n  value: %s" $m) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SASL_MECHANISM_INTER_BROKER_PROTOCOL\n  value: %s" $m) -}}
{{- /* KAFKA_OPTS 在镜像的排除表里，不会变成 server.properties；SASL 必须走全局 JAAS 文件 */ -}}
{{- $lines = append $lines "- name: KAFKA_OPTS\n  value: \"-Djava.security.auth.login.config=/etc/kafka/secrets/broker_jaas.conf\"" -}}
{{- if .Values.auth.authorization.enabled -}}
{{- $lines = append $lines "- name: KAFKA_AUTHORIZER_CLASS_NAME\n  value: org.apache.kafka.metadata.authorizer.StandardAuthorizer" -}}
{{- $lines = append $lines (printf "- name: KAFKA_SUPER_USERS\n  value: %q" (include "kafka.superUsers" .)) -}}
{{- $lines = append $lines "- name: KAFKA_ALLOW_EVERYONE_IF_NO_ACL_FOUND\n  value: \"false\"" -}}
{{- end -}}
{{- end -}}
{{- if include "kafka.isTls" . -}}
{{- $tlsSecret := include "kafka.tlsSecretName" (dict "ctx" . "role" "broker") -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_KEYSTORE_TYPE\n  value: %s" (include "kafka.tlsKeystoreType" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_KEYSTORE_FILENAME\n  value: %s" (include "kafka.tlsKeystoreFilename" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_KEYSTORE_CREDENTIALS\n  value: %s" (include "kafka.tlsKeystoreCredentialsFile" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_KEY_CREDENTIALS\n  value: %s" (include "kafka.tlsKeyCredentialsFile" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_CLIENT_AUTH\n  value: %s" (toString .Values.tls.clientAuth)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM\n  value: %q" (toString .Values.tls.endpointIdentificationAlgorithm)) -}}
{{- /*
    信任库必须无条件配置，哪怕 clientAuth=none。
    clientAuth 只管「要不要校验客户端证书」，而 broker 之间互连时自己也是客户端，
    仍然要校验对端的服务端证书；不配信任库就会去翻 JVM 自带的 cacerts，
    自签 CA 不在里面，握手直接失败。
    镜像的 configure 脚本只在 clientAuth 为 requested/required 时才导出
    KAFKA_SSL_TRUSTSTORE_LOCATION/PASSWORD，所以这里自己补上；
    两个分支取值完全一致，重复设置不会打架。
*/ -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_TRUSTSTORE_TYPE\n  value: %s" (include "kafka.tlsTruststoreType" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_TRUSTSTORE_LOCATION\n  value: /etc/kafka/secrets/%s" (include "kafka.tlsTruststoreFilename" .)) -}}
{{- $lines = append $lines (printf "- name: KAFKA_SSL_TRUSTSTORE_PASSWORD\n  valueFrom:\n    secretKeyRef:\n      name: %s\n      key: %s" $tlsSecret (include "kafka.tlsTruststoreCredentialsFile" .)) -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end -}}

{{- define "kafka.brokerSecurityVolumes" -}}
{{- $lines := list -}}
{{- if include "kafka.isTls" . -}}
{{- $lines = append $lines (printf "- name: kafka-pem\n  secret:\n    secretName: %s\n    defaultMode: 0440" (include "kafka.tlsSecretName" (dict "ctx" . "role" "broker"))) -}}
{{- $lines = append $lines "- name: kafka-secrets\n  emptyDir: {}" -}}
{{- if include "kafka.isSasl" . -}}
{{- $lines = append $lines (printf "- name: kafka-auth\n  secret:\n    secretName: %s\n    defaultMode: 0440" (include "kafka.authSecretName" .)) -}}
{{- end -}}
{{- else if include "kafka.isSasl" . -}}
{{- $lines = append $lines (printf "- name: kafka-secrets\n  secret:\n    secretName: %s\n    defaultMode: 0440" (include "kafka.authSecretName" .)) -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end -}}

{{- define "kafka.brokerSecurityVolumeMounts" -}}
{{- $lines := list -}}
{{- $lines = append $lines "- name: kafka-secrets\n  mountPath: /etc/kafka/secrets\n  readOnly: true" -}}
{{- if include "kafka.isTls" . -}}
{{- $lines = append $lines "- name: kafka-pem\n  mountPath: /etc/kafka/pem\n  readOnly: true" -}}
{{- if include "kafka.isSasl" . -}}
{{- $lines = append $lines "- name: kafka-auth\n  mountPath: /etc/kafka/auth\n  readOnly: true" -}}
{{- end -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end -}}

{{/* 初始化容器只在开 TLS 时出现：把 PEM 转成 PKCS12，并把 JAAS 一并搬进可写目录 */}}
{{- define "kafka.securityInitContainer" -}}
{{- if include "kafka.isTls" . -}}
{{- $img := include "kafka.image" . -}}
{{- if .Values.tls.initImage -}}
{{- $img = toString .Values.tls.initImage -}}
{{- end -}}
- name: secrets-init
  image: {{ $img | quote }}
  imagePullPolicy: {{ .Values.image.pullPolicy }}
  command:
    - /bin/sh
    - -c
    - |
      set -eu
      dest=/etc/kafka/secrets
      mkdir -p "$dest"

      # SASL：JAAS 文件搬进可写目录（readOnly 的 Secret 挂载点没法被 KAFKA_OPTS 之外的东西共用）
      if [ -f /etc/kafka/auth/broker_jaas.conf ]; then
        cp /etc/kafka/auth/broker_jaas.conf "$dest/broker_jaas.conf"
      fi

      # TLS：chart 自签的 PEM 需要转成 PKCS12；
      #      用户自备（certSource=existing）时没有 server.crt，原样复制即可
      if [ -f /etc/kafka/pem/server.crt ]; then
        if ! command -v openssl >/dev/null 2>&1; then
          echo "ERROR: 当前镜像里没有 openssl，无法把 PEM 证书转成 PKCS12。" >&2
          echo "       三种解法：1) 换用自带 openssl 的镜像；2) 设置 tls.initImage 指向一个带 openssl 的小镜像；" >&2
          echo "                 3) 设 tls.certSource=existing，直接提供 PKCS12/JKS 密钥库。" >&2
          exit 1
        fi
        cp /etc/kafka/pem/keystore.creds "$dest/{{ include "kafka.tlsKeystoreCredentialsFile" . }}"
        cp /etc/kafka/pem/truststore.creds "$dest/{{ include "kafka.tlsTruststoreCredentialsFile" . }}"
        pass=$(cat /etc/kafka/pem/keystore.creds)
        openssl pkcs12 -export -name kafka \
          -inkey /etc/kafka/pem/server.key \
          -in /etc/kafka/pem/server.crt \
          -certfile /etc/kafka/pem/ca.crt \
          -out "$dest/{{ include "kafka.tlsKeystoreFilename" . }}" \
          -passout "pass:$pass"
        openssl pkcs12 -export -nokeys -name ca \
          -in /etc/kafka/pem/ca.crt \
          -out "$dest/{{ include "kafka.tlsTruststoreFilename" . }}" \
          -passout "pass:$pass"
      else
        for f in /etc/kafka/pem/*; do
          if [ -f "$f" ]; then cp "$f" "$dest/"; fi
        done
      fi

      chmod 0440 "$dest"/* 2>/dev/null || true
  resources:
    {{- toYaml .Values.tls.initResources | nindent 4 }}
  securityContext:
    {{- toYaml .Values.containerSecurityContext | nindent 4 }}
  volumeMounts:
    - name: kafka-secrets
      mountPath: /etc/kafka/secrets
    - name: kafka-pem
      mountPath: /etc/kafka/pem
      readOnly: true
    {{- if include "kafka.isSasl" . }}
    - name: kafka-auth
      mountPath: /etc/kafka/auth
      readOnly: true
    {{- end }}
{{- end -}}
{{- end -}}
