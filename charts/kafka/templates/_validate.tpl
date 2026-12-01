{{- /*
  values 语义校验。

  helm lint / install / upgrade 都会执行这里；不通过就 fail，渲染直接中止。
  目的是把「k8s API Server 抛出的晦涩报错」或「Kafka 启动后才发现的问题」
  换成「告诉用户该改哪个字段」——
  例如 node.id 撞车时，Kafka 的报错是
    java.lang.IllegalArgumentException: Duplicate node id
  而且是运行到一半才出现，看不出是 values 写错了。
*/ -}}

{{- define "kafka.validate" -}}
{{- $mode := toString .Values.mode -}}
{{- if not (has $mode (list "combined" "separated")) -}}
  {{- fail (printf "\n[values 校验失败] mode = %q 不是合法取值。\n只能是 combined（broker 与 controller 合设）或 separated（两者分离部署）。\n" $mode) -}}
{{- end -}}

{{- /* 覆盖名称会进对象名，提前校验 */ -}}
{{- with .Values.fullnameOverride -}}
  {{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" (toString .)) -}}
    {{- fail (printf "\n[values 校验失败] fullnameOverride = %q 不是合法的资源名称。\n只能包含小写字母、数字、'-' 和 '.'，且必须以字母或数字开头结尾（例如 ideas-kafka）。\n" (toString .)) -}}
  {{- end -}}
{{- end -}}

{{- /* 副本数 */ -}}
{{- if lt (int .Values.broker.replicaCount) 1 -}}
  {{- fail "\n[values 校验失败] broker.replicaCount 必须 >= 1。\n" -}}
{{- end -}}
{{- if not (include "kafka.isCombined" .) -}}
  {{- if lt (int .Values.controller.replicaCount) 1 -}}
    {{- fail "\n[values 校验失败] controller.replicaCount 必须 >= 1。\n" -}}
  {{- end -}}
  {{- if eq (mod (int .Values.controller.replicaCount) 2) 0 -}}
    {{- fail (printf "\n[values 校验失败] controller.replicaCount = %d 是偶数。\nKRaft 静态仲裁组需要过半节点存活才能选出 leader，偶数不会更可靠：\n  3 副本容忍 1 个故障，4 副本同样只容忍 1 个故障，却多占一份资源。\n请改成 3 或 5。\n" (int .Values.controller.replicaCount)) -}}
  {{- end -}}
{{- end -}}

{{- /* node.id 不能撞车：separated 模式下 controller 与 broker 各占一段 */ -}}
{{- $cBase := int (include "kafka.controllerNodeIdBase" .) -}}
{{- $cCount := int (include "kafka.controllerCount" .) -}}
{{- $bBase := int .Values.broker.nodeIdBase -}}
{{- $bCount := int .Values.broker.replicaCount -}}
{{- if lt $cBase 0 -}}
  {{- fail "\n[values 校验失败] controller.nodeIdBase 不能为负数。\n" -}}
{{- end -}}
{{- if lt $bBase 0 -}}
  {{- fail "\n[values 校验失败] broker.nodeIdBase 不能为负数。\n" -}}
{{- end -}}
{{- if not (include "kafka.isCombined" .) -}}
  {{- $cEnd := add $cBase (sub $cCount 1) -}}
  {{- $bEnd := add $bBase (sub $bCount 1) -}}
  {{- if and (le $cBase $bEnd) (le $bBase $cEnd) -}}
    {{- fail (printf "\n[values 校验失败] node.id 区间重叠。\ncontroller: %d..%d（controller.nodeIdBase=%d, replicaCount=%d）\nbroker    : %d..%d（broker.nodeIdBase=%d, replicaCount=%d）\nnode.id 在整个 KRaft 集群里必须唯一。请把两段错开，例如 controller 从 0 起、broker 从 100 起。\n" $cBase $cEnd $cBase $cCount $bBase $bEnd $bBase $bCount) -}}
  {{- end -}}
{{- end -}}

{{- /* 集群 ID 格式 */ -}}
{{- with .Values.clusterId -}}
  {{- $cid := toString . -}}
  {{- if ne (len $cid) 22 -}}
    {{- fail (printf "\n[values 校验失败] clusterId = %q 长度为 %d，Kafka 要求正好 22 位。\n这是 base64url 编码的 16 字节 UUID，可用下面任一方式生成：\n  kafka-storage.sh random-uuid\n  head -c 16 /dev/urandom | base64 | tr '+/' '-_' | tr -d '='\n留空则由 chart 自动生成并写入 Secret。\n" $cid (len $cid)) -}}
  {{- end -}}
  {{- if not (regexMatch "^[A-Za-z0-9_-]{22}$" $cid) -}}
    {{- fail (printf "\n[values 校验失败] clusterId = %q 含非法字符。\n只允许 base64url 字符集：大写字母、小写字母、数字、'-'、'_'。\n" $cid) -}}
  {{- end -}}
{{- end -}}

{{- /* 外部访问 */ -}}
{{- if .Values.broker.external.enabled -}}
  {{- $t := toString .Values.broker.external.type -}}
  {{- if not (has $t (list "NodePort" "LoadBalancer")) -}}
    {{- fail (printf "\n[values 校验失败] broker.external.type = %q 不支持。\n只能是 NodePort 或 LoadBalancer。\n" $t) -}}
  {{- end -}}
  {{- if not .Values.broker.external.hostPattern -}}
    {{- fail "\n[values 校验失败] broker.external.enabled=true 但 broker.external.hostPattern 为空。\n开启外部访问后，每个 broker 都要在 advertised.listeners 里宣告一个「外部客户端能解析」的地址，\n否则客户端拿到集群内 Pod DNS，连不上。请填写地址模板，例如：\n  broker:\n    external:\n      enabled: true\n      hostPattern: kafka-{ordinal}.corp.example.com\n其中 {ordinal} 会被替换成 Pod 序号（0、1、2…）。\n" -}}
  {{- end -}}
  {{- $np := .Values.broker.external.nodePorts -}}
  {{- if and $np (lt (len $np) (int .Values.broker.replicaCount)) -}}
    {{- fail (printf "\n[values 校验失败] broker.external.nodePorts 只给了 %d 个端口，但 broker 有 %d 个 Pod。\n要么一个都不填（由集群自动分配，但此时必须手工填 broker.external.advertisedPort），\n要么按 Pod 序号顺序给满。\n" (len $np) (int .Values.broker.replicaCount)) -}}
  {{- end -}}
{{- end -}}

{{- /* 端口不能撞车 */ -}}
{{- $bp := int .Values.kafka.brokerPort -}}
{{- $cp := int .Values.kafka.controllerPort -}}
{{- $ep := int .Values.kafka.externalPort -}}
{{- if or (eq $bp $cp) (eq $bp $ep) (eq $cp $ep) -}}
  {{- fail (printf "\n[values 校验失败] 端口冲突：brokerPort=%d controllerPort=%d externalPort=%d，三者必须互不相同。\n" $bp $cp $ep) -}}
{{- end -}}

{{- /* 生成的名称长度（StatefulSet 名 + "-controller-headless" 后缀要能被 63 字符截断消化） */ -}}
{{- $ctrlHeadless := include "kafka.controllerHeadlessName" . -}}
{{- if gt (len $ctrlHeadless) 63 -}}
  {{- fail (printf "\n[values 校验失败] 生成的 Service 名称过长（%d 字符 > 63）：%s\n请缩短 fullnameOverride。\n" (len $ctrlHeadless) $ctrlHeadless) -}}
{{- end -}}
{{- end -}}
