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
{{- $out := printf "PLAINTEXT://:%d" (int .Values.kafka.brokerPort) -}}
{{- if include "kafka.isCombined" . -}}
{{- $out = printf "PLAINTEXT://:%d,CONTROLLER://:%d" (int .Values.kafka.brokerPort) (int .Values.kafka.controllerPort) -}}
{{- end -}}
{{- if .Values.broker.external.enabled -}}
{{- $out = printf "%s,EXTERNAL://:%d" $out (int .Values.kafka.externalPort) -}}
{{- end -}}
{{- $out -}}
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
