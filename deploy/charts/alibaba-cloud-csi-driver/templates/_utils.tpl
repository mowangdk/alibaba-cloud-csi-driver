{{- define "registry" -}}
{{- $vpc := (eq .deploy.network "vpc") -}}
{{- if (eq .deploy.network nil) -}}
    {{- $vpc = .deploy.ecs -}}
{{- end -}}
{{- if $vpc -}}
    {{- if (ne .images.registryVPC nil) -}}
        {{- .images.registryVPC -}}
    {{- else if (eq .deploy.regionID nil) -}}
        registry-cn-hangzhou.ack.aliyuncs.com
    {{- else -}}
        registry-{{ .deploy.regionID }}-vpc.ack.aliyuncs.com
    {{- end -}}
{{- else -}}
    {{- if (ne .images.registry nil) -}}
        {{- .images.registry -}}
    {{- else if (eq .deploy.regionID nil) -}}
        registry-cn-hangzhou.ack.aliyuncs.com
    {{- else -}}
        registry-{{ .deploy.regionID }}.ack.aliyuncs.com
    {{- end -}}
{{- end -}}
{{- end -}}


{{- define "imageSpec" -}}
{{- $v := index . 0 -}}
{{- $container := index . 1 -}}
{{- $cv := get $v.images $container -}}
{{ printf "%s/%s:%s" (include "registry" $v) $cv.repo $cv.tag | quote }}
{{- end -}}

{{- define "enabledPlugins" -}}
    {{- $drivers := list -}}
    {{- $csi := . -}}
    {{- range $key := tuple "disk" "nas" "oss" "bmcpfs" "ens" }}
        {{- if (index $csi $key).enabled -}}
            {{- $drivers = append $drivers $key -}}
        {{- end -}}
    {{- end -}}
    {{- $drivers | join "," -}}
{{- end -}}

{{- define "enabledControllers" -}}
    {{- $drivers := list -}}
    {{- $csi := . -}}
    {{- range $key := tuple "disk" "nas" "oss" "bmcpfs" "ens" }}
        {{- $val := index $csi $key -}}
        {{- if and $val.enabled $val.controller.enabled -}}
            {{- $drivers = append $drivers $key -}}
        {{- end -}}
    {{- end -}}
    {{- $drivers | join "," -}}
{{- end -}}

{{- define "akEnv" -}}
{{- if .enabled -}}
- name: ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ .secretName }}
      key: {{ default "id" .idKey }}
- name: ACCESS_KEY_SECRET
  valueFrom:
    secretKeyRef:
      name: {{ .secretName }}
      key: {{ default "secret" .secretKey }}
{{- end -}}
{{- end -}}

{{- define "kubeletDirEnv" -}}
{{- $d := clean . -}}
{{- if ne $d "/var/lib/kubelet" -}}
- name: KUBELET_ROOT_DIR
  value: {{ $d | quote }}
{{- end -}}
{{- end -}}

{{- /*
Combined csi-sidecars (AIO) container replacing the standalone external
attacher/provisioner/resizer/snapshotter sidecars of one driver. Enabled by
deploy.sidecars.aio.enabled. Call with (dict "root" $ "driver" "disk" "port" 8080).
The process shares one --attacher-timeout/--attacher-worker-threads across
provisioner and attacher, so the values below take the max of the standalone
sidecars.
*/ -}}
{{- define "aioSidecar" -}}
{{- $root := .root -}}
{{- $driver := .driver -}}
{{- /* Match the standalone sidecar set exactly: oss has no resizer. The OSS
controller socket serves no csi.v1.Node service, and the AIO resizer treats
the Unimplemented NodeGetCapabilities as fatal (the standalone resizer is
simply not deployed for oss), so enabling it here would crash-loop. */ -}}
{{- $controllers := list "provisioner" -}}
{{- if ne $driver "oss" -}}
{{- $controllers = append $controllers "resizer" -}}
{{- end -}}
{{- if has $driver (list "disk" "oss" "bmcpfs" "ens") -}}
{{- $controllers = prepend $controllers "attacher" -}}
{{- end -}}
{{- if eq $driver "disk" -}}
{{- $controllers = append $controllers "snapshotter" -}}
{{- end -}}
{{- $fstype := "ext4" -}}
{{- if eq $driver "nas" }}{{ $fstype = "nfs" }}{{ else if eq $driver "oss" }}{{ $fstype = "ossfs" }}{{ else if eq $driver "bmcpfs" }}{{ $fstype = "bmcpfs" }}{{ end -}}
{{- $workers := 32 -}}
{{- if eq $driver "disk" }}{{ $workers = 1200 }}{{ else if eq $driver "bmcpfs" }}{{ $workers = 256 }}{{ end -}}
- name: csi-sidecars-{{ $driver }}
  image: {{ include "imageSpec" (list $root.Values "csiSidecars") }}
  args:
    - --csi-address=/csi/csi.sock
    - --controllers={{ $controllers | join "," }}
    - --http-endpoint=:{{ .port }}
    - --leader-election=true
    - --v=5
    - --logging-format={{ $root.Values.logging.format }}
    - --kube-api-qps=1000
    - --kube-api-burst=2000
    - --attacher-worker-threads={{ $workers }}
    - --attacher-timeout=150s
    - --retry-interval-start=500ms
    - --provisioner-volume-name-prefix={{ $driver }}
    - --provisioner-default-fstype={{ $fstype }}
    - --provisioner-extra-create-metadata=true
    - --resizer-handle-volume-inuse-error=false
{{- if or (eq $driver "disk") (eq $driver "local") (eq $driver "ens") }}
    - --provisioner-strict-topology=true
{{- end }}
{{- if eq $driver "disk" }}
    # Pass pv/pvc name to ControllerModifyVolume so the driver can keep the
    # disktype label / volume-topology annotation on the PV in sync.
    - --resizer-extra-modify-metadata
    - --feature-gates=CSIVolumeGroupSnapshot=true
    - --snapshotter-snapshot-name-prefix=alibabacloud-disk
    - --snapshotter-groupsnapshot-name-prefix=alibabacloud-disk
    - --snapshotter-extra-create-metadata=true
{{- end }}
  resources:
    requests:
      cpu: 10m
      memory: 16Mi
    limits:
      cpu: "1"
      memory: 2Gi
  ports:
    - containerPort: {{ .port }}
      name: {{ $driver }}-aio-http
      protocol: TCP
  # No HTTP probes: unlike the standalone sidecars (which bind their HTTP
  # port on every replica and answer /healthz/leader-election even when not
  # leading), the combined process binds its port only after winning the
  # consolidated Lease AND taking over every legacy Lease. Standby replicas
  # never bind it, so any HTTP probe would fail forever: liveness would kill
  # them in a loop, readiness would keep them unready and deadlock rollouts.
  # The leader's health is still scraped via the {{ $driver }}-aio-http port.
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
  volumeMounts:
    - name: {{ $driver }}-provisioner-dir
      mountPath: /csi
{{- end -}}

{{- define "nasNeedsOidcProxyCA" -}}
{{- $needs := false -}}
{{- range .tokenRequests -}}
{{- if ne .audience "sts.aliyuncs.com" -}}
{{- $needs = true -}}
{{- end -}}
{{- end -}}
{{- if $needs }}true{{- end -}}
{{- end -}}

{{- define "networkEnv" -}}
{{- if (ne .network nil) -}}
- name: ALIBABA_CLOUD_NETWORK_TYPE
  value: {{ .network | quote }}
{{- else if .ecs -}}
- name: ALIBABA_CLOUD_NETWORK_TYPE
  value: "vpc"
{{- end -}}
{{- end -}}
