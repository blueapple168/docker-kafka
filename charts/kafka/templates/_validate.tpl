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

{{- /* ---------------------------------------------------------------------
     容器资源声明
     本 chart 要求每个容器都显式给出 requests 与 limits（cpu + memory 四项），
     缺一项就在渲染阶段 fail。两个理由：
       1) 命名空间开了 ResourceQuota（要求 limits.cpu / limits.memory 必填）时，
          缺一项会让 Pod 创建被 API Server 拒绝，helm install --wait 直接卡到超时；
       2) 没写 requests 的容器被算作 BestEffort，节点资源紧张时最先被驱逐 ——
          Kafka 是有状态服务，被驱逐要重放日志，代价很高。

     只校验「本次渲染真的会出现的容器」，避免报一堆用不上的字段：
       broker      始终存在
       controller  仅 separated
       secrets-init 仅开 TLS
       清理 Job     仅 cleanup.enabled
--------------------------------------------------------------------- */ -}}
{{- $resList := list (dict "who" "broker.resources" "res" .Values.broker.resources) -}}
{{- if not (include "kafka.isCombined" .) -}}
  {{- $resList = append $resList (dict "who" "controller.resources" "res" .Values.controller.resources) -}}
{{- end -}}
{{- if include "kafka.isTls" . -}}
  {{- $resList = append $resList (dict "who" "tls.initResources" "res" .Values.tls.initResources) -}}
{{- end -}}
{{- if .Values.cleanup.enabled -}}
  {{- $resList = append $resList (dict "who" "cleanup.resources" "res" .Values.cleanup.resources) -}}
{{- end -}}
{{- range $c := $resList -}}
  {{- $r := default (dict) $c.res -}}
  {{- $req := default (dict) $r.requests -}}
  {{- $lim := default (dict) $r.limits -}}
  {{- range $f := list "cpu" "memory" -}}
    {{- if not (index $req $f) -}}
      {{- fail (printf "\n[values 校验失败] %s.requests.%s 缺失。\n本 chart 要求每个容器都显式声明 requests 与 limits（cpu + memory 四项齐全）。\n没有 requests 的容器会被算作 BestEffort，节点资源紧张时最先被驱逐；\nKafka 是有状态服务，被驱逐要重放日志，代价很高。\n" $c.who $f) -}}
    {{- end -}}
    {{- if not (index $lim $f) -}}
      {{- fail (printf "\n[values 校验失败] %s.limits.%s 缺失。\n本 chart 要求每个容器都显式声明 requests 与 limits（cpu + memory 四项齐全）。\n命名空间若开了 ResourceQuota（要求 limits.cpu / limits.memory 必填），\n缺这一项会让 Pod 创建被 API Server 拒绝，helm install --wait 会卡到超时。\n" $c.who $f) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- /* ---------------------------------------------------------------------
     JVM 参数

     堆 = min(limit × 百分比, maxHeap)，两级都要能解析：
       - 百分比必须是合法区间，initial > max 会让 JVM 启动直接报错；
       - maxHeap 解析不出来就等于不封顶，大内存节点上堆会失控，必须拦。
     只有 variant=jvm 才校验，native 变体根本不注入这些参数。
--------------------------------------------------------------------- */ -}}
{{- if eq (include "kafka.imageVariant" .) "jvm" -}}
  {{- $maxPct := float64 .Values.jvm.maxRAMPercentage -}}
  {{- $initPct := float64 .Values.jvm.initialRAMPercentage -}}
  {{- if or (le $maxPct 0.0) (gt $maxPct 100.0) -}}
    {{- fail (printf "\n[values 校验失败] jvm.maxRAMPercentage = %v 越界。\n该值表示堆上限占容器内存 limit 的百分比，必须在 (0, 100] 之间。\nKafka 还需要留出非堆内存与 OS 页缓存，实践上 50~80 比较合理。\n" .Values.jvm.maxRAMPercentage) -}}
  {{- end -}}
  {{- if or (le $initPct 0.0) (gt $initPct $maxPct) -}}
    {{- fail (printf "\n[values 校验失败] jvm.initialRAMPercentage = %v 不合法。\n必须 > 0 且 <= jvm.maxRAMPercentage（当前 %v），否则 JVM 启动时会直接报\n「Initial heap size set to a larger value than the maximum heap size」。\n" .Values.jvm.initialRAMPercentage .Values.jvm.maxRAMPercentage) -}}
  {{- end -}}
  {{- if .Values.jvm.maxHeap -}}
    {{- $capMi := int (include "kafka.memoryToMi" (toString .Values.jvm.maxHeap)) -}}
    {{- if le $capMi 0 -}}
      {{- fail (printf "\n[values 校验失败] jvm.maxHeap = %q 无法识别。\n支持 6Gi / 6144Mi / 6G / 6144M / 纯字节数；写错会导致上限失效，\n大内存节点上堆会被算成 limit 的一半。\n" (toString .Values.jvm.maxHeap)) -}}
    {{- end -}}
    {{- /* 封顶要用 limit 算百分比，limit 解析不出来就静默不封顶 —— 这里提前拦掉 */ -}}
    {{- $jvmLimits := list (dict "who" "broker.resources.limits.memory" "v" .Values.broker.resources.limits.memory) -}}
    {{- if not (include "kafka.isCombined" .) -}}
      {{- $jvmLimits = append $jvmLimits (dict "who" "controller.resources.limits.memory" "v" .Values.controller.resources.limits.memory) -}}
    {{- end -}}
    {{- range $x := $jvmLimits -}}
      {{- if le (int (include "kafka.memoryToMi" (toString $x.v))) 0 -}}
        {{- fail (printf "\n[values 校验失败] %s = %q 无法识别，无法判断是否需要按 jvm.maxHeap 封顶。\n支持 8Gi / 8192Mi / 8G 等写法。\n" $x.who (toString $x.v)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- /* ---------------------------------------------------------------------
     机架感知

     拓扑打散和 broker.rack 是两件事，配置上有两个硬约束：
       1) readNodeLabel 要靠 topologyKey 才知道读哪个标签，缺了它等于什么都没做；
       2) broker.rack 只能有一个来源 —— 既要读 Node 标签又在 kafka.config 里
          手写 broker.rack，运行时会互相覆盖，结果不可预期。
--------------------------------------------------------------------- */ -}}
{{- if .Values.rackAwareness.readNodeLabel -}}
  {{- if not .Values.rackAwareness.topologyKey -}}
    {{- fail "\n[values 校验失败] rackAwareness.readNodeLabel=true 但 rackAwareness.topologyKey 为空。\nreadNodeLabel 要按 topologyKey 去 Node 上取标签值，没有键就无从读起。\n常用值：topology.kubernetes.io/zone。\n" -}}
  {{- end -}}
  {{- if hasKey (.Values.kafka.config | default dict) "broker.rack" -}}
    {{- fail "\n[values 校验失败] rackAwareness.readNodeLabel=true 与 kafka.config 里的 broker.rack 冲突。\n两者都会设置 KAFKA_BROKER_RACK，运行时会互相覆盖。\n要么删掉 kafka.config 里的 broker.rack（推荐，让 chart 按 Node 标签自动算），\n要么把 rackAwareness.readNodeLabel 关掉、手工维护这个值。\n" -}}
  {{- end -}}
{{- end -}}

{{- /* metadata.version 只能有一个来源，否则 broker 上会出现同名 env 互相覆盖 */ -}}
{{- if and .Values.kafka.metadataVersion (hasKey (.Values.kafka.config | default dict) "metadata.version") -}}
  {{- fail "\n[values 校验失败] kafka.metadataVersion 与 kafka.config 里的 metadata.version 同时存在。\n两者都会生成 KAFKA_METADATA_VERSION，broker 上会互相覆盖。\n请只保留 kafka.metadataVersion（它有专用字段，会同时注入 broker 与 controller）。\n" -}}
{{- end -}}

{{- /* 生成的名称长度（StatefulSet 名 + "-controller-headless" 后缀要能被 63 字符截断消化） */ -}}
{{- $ctrlHeadless := include "kafka.controllerHeadlessName" . -}}
{{- if gt (len $ctrlHeadless) 63 -}}
  {{- fail (printf "\n[values 校验失败] 生成的 Service 名称过长（%d 字符 > 63）：%s\n请缩短 fullnameOverride。\n" (len $ctrlHeadless) $ctrlHeadless) -}}
{{- end -}}

{{- /* ---------------------------------------------------------------------
     认证
--------------------------------------------------------------------- */ -}}
{{- $proto := toString .Values.auth.protocol | upper -}}
{{- if not (has $proto (list "PLAINTEXT" "SASL_PLAINTEXT" "SSL" "SASL_SSL")) -}}
  {{- fail (printf "\n[values 校验失败] auth.protocol = %q 不是合法取值。\n只能是下面四种之一：\n  PLAINTEXT       无密码、不加密\n  SASL_PLAINTEXT  密码认证、不加密\n  SSL             只加密、不做密码认证\n  SASL_SSL        密码认证 + 加密\n" (toString .Values.auth.protocol)) -}}
{{- end -}}

{{- if hasPrefix "SASL_" $proto -}}
  {{- $mech := toString .Values.auth.sasl.mechanism | upper -}}
  {{- if not (has $mech (list "PLAIN" "SCRAM-SHA-256" "SCRAM-SHA-512")) -}}
    {{- fail (printf "\n[values 校验失败] auth.sasl.mechanism = %q 不是合法取值。\n只能是 PLAIN / SCRAM-SHA-256 / SCRAM-SHA-512。\n" (toString .Values.auth.sasl.mechanism)) -}}
  {{- end -}}
  {{- $ibUser := toString .Values.auth.sasl.interBrokerUsername -}}
  {{- if not $ibUser -}}
    {{- fail "\n[values 校验失败] auth.sasl.interBrokerUsername 为空。\nbroker 之间互连也要认证，必须有一个集群内部账号，例如 broker。\n" -}}
  {{- end -}}
  {{- $seen := list -}}
  {{- range $i, $u := .Values.auth.sasl.users -}}
    {{- $n := toString $u.username -}}
    {{- if not $n -}}
      {{- fail (printf "\n[values 校验失败] auth.sasl.users[%d].username 为空。\n" $i) -}}
    {{- end -}}
    {{- if has $n $seen -}}
      {{- fail (printf "\n[values 校验失败] auth.sasl.users 里用户名 %q 重复。\nSCRAM/PLAIN 的用户名在集群内唯一，重复会导致后一个把前一个覆盖掉。\n" $n) -}}
    {{- end -}}
    {{- if eq $n $ibUser -}}
      {{- fail (printf "\n[values 校验失败] auth.sasl.users 里的 %q 与 interBrokerUsername 同名。\n内部账号与客户端账号请分开，否则轮换密码时会互相牵连。\n" $n) -}}
    {{- end -}}
    {{- $seen = append $seen $n -}}
  {{- end -}}
  {{- /*
     密码长度与字符集
     太短的密码没有意义；含空白 / 逗号 / 方括号 / 等号 / 双引号的密码会直接
     把启动参数或 JAAS 解析搞坏，而报错发生在 broker 启动阶段、日志里只剩
     一句语法错误，很难反推到 values 上，所以在这里提前拦住。
  */ -}}
  {{- $pws := list (dict "who" "auth.sasl.interBrokerPassword" "val" (toString .Values.auth.sasl.interBrokerPassword)) -}}
  {{- range $u := .Values.auth.sasl.users -}}
    {{- $pws = append $pws (dict "who" (printf "auth.sasl.users[%s].password" (toString $u.username)) "val" (toString $u.password)) -}}
  {{- end -}}
  {{- range $p := $pws -}}
    {{- if $p.val -}}
      {{- if lt (len $p.val) 8 -}}
        {{- fail (printf "\n[values 校验失败] %s 长度只有 %d 位，至少 8 位。\nchart 默认给的是 20 位初始密码，可以直接用，也可以换成你自己的。\n" $p.who (len $p.val)) -}}
      {{- end -}}
      {{- if regexMatch "\\s" $p.val -}}
        {{- fail (printf "\n[values 校验失败] %s 含空白字符。\n密码会被拼进 STORAGE_FORMAT_ARGS（该变量按空白切分成参数），含空白会让 broker 启动失败。\n" $p.who) -}}
      {{- end -}}
      {{- range $bad := list "," "[" "]" "=" "\"" -}}
        {{- if contains $bad $p.val -}}
          {{- fail (printf "\n[values 校验失败] %s 含字符 %q。\n该字符会破坏 --add-scram 的 [name=..,password=..] 解析或 JAAS 里的 password=\"..\"。\n特殊字符请用 @ # ! %% ^ & * + - _ 这一类。\n" $p.who $bad) -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if .Values.auth.authorization.enabled -}}
    {{- if not (include "kafka.superUsers" .) -}}
      {{- fail "\n[values 校验失败] 开启了 auth.authorization 但没有任何超级用户。\nsuper.users 为空时，开启 ACL 后连 broker 自己都无权操作元数据。\n请至少保留 inter-broker 账号（正常配置下会自动并入）。\n" -}}
    {{- end -}}
  {{- end -}}
{{- else -}}
  {{- if .Values.auth.authorization.enabled -}}
    {{- fail (printf "\n[values 校验失败] auth.authorization.enabled=true，但 auth.protocol = %s 没有密码认证。\nACL 鉴权依赖 SASL 提供「你是谁」，没有 SASL 时所有请求都以 ANONYMOUS 身份进来，\n开启 ACL 只会把整个集群锁死。请把 auth.protocol 改成 SASL_PLAINTEXT 或 SASL_SSL。\n" $proto) -}}
  {{- end -}}
  {{- if .Values.auth.existingSecret -}}
    {{- fail "\n[values 校验失败] auth.existingSecret 已填写，但 auth.protocol 不是 SASL_*。\n没有 SASL 就不会挂载认证材料，这个 Secret 永远不会被用到，多半是 protocol 忘了改。\n" -}}
  {{- end -}}
{{- end -}}

{{- /* ---------------------------------------------------------------------
     TLS
--------------------------------------------------------------------- */ -}}
{{- if hasSuffix "SSL" $proto -}}
  {{- $src := toString .Values.tls.certSource -}}
  {{- if not (has $src (list "auto" "existing")) -}}
    {{- fail (printf "\n[values 校验失败] tls.certSource = %q 不是合法取值。\n只能是 auto（chart 自签）或 existing（使用你自备的 Secret）。\n" $src) -}}
  {{- end -}}
  {{- $ca := toString .Values.tls.clientAuth -}}
  {{- if not (has $ca (list "none" "requested" "required")) -}}
    {{- fail (printf "\n[values 校验失败] tls.clientAuth = %q 不是合法取值。\n只能是 none / requested / required。\n" $ca) -}}
  {{- end -}}
  {{- $days := int .Values.tls.validityDays -}}
  {{- if lt $days 1 -}}
    {{- fail (printf "\n[values 校验失败] tls.validityDays = %d，必须 >= 1。\n默认 36500（100 年），自签场景下等于不过期。\n" $days) -}}
  {{- end -}}
  {{- if lt (int .Values.tls.caValidityDays) $days -}}
    {{- fail (printf "\n[values 校验失败] tls.caValidityDays = %d 小于 tls.validityDays = %d。\nCA 比服务端证书先过期，证书链在校验时会直接判为无效。\nCA 的有效期必须 >= 服务端证书。\n" (int .Values.tls.caValidityDays) $days) -}}
  {{- end -}}
  {{- if eq $src "existing" -}}
    {{- if not .Values.tls.existingSecret -}}
      {{- fail "\n[values 校验失败] tls.certSource=existing 但 tls.existingSecret 为空。\n请填写包含 keystore / truststore / 口令文件的 Secret 名称。\n该 Secret 会被整体挂到 /etc/kafka/secrets，键名要与 tls.keystoreFilename 等字段对得上。\n" -}}
    {{- end -}}
    {{- if not .Values.tls.keystoreFilename -}}
      {{- fail "\n[values 校验失败] tls.keystoreFilename 为空。\n镜像的 configure 脚本会用它在 /etc/kafka/secrets 下找密钥库文件，不能留空。\n" -}}
    {{- end -}}
    {{- if and (ne $ca "none") (not .Values.tls.truststoreFilename) -}}
      {{- fail "\n[values 校验失败] tls.clientAuth 不是 none，但 tls.truststoreFilename 为空。\n校验客户端证书必须有信任库。\n" -}}
    {{- end -}}
  {{- else -}}
    {{- /*
      自签模式下不校验 broker.external 的域名是否进了 SAN：
      客户端可以关掉主机名校验，硬失败反而挡掉合法用法。
      这个提示放在 NOTES.txt 里输出。
    */ -}}
  {{- end -}}
{{- end -}}
{{- end -}}
