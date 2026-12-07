{{- define "fleetman-lib.service" -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "fleetman-lib.fullname" . }}
  labels:
    {{- include "fleetman-lib.labels" . | nindent 4 }}
spec:
  type: {{ .Values.service.type }}
  selector:
    {{- include "fleetman-lib.selectorLabels" . | nindent 4 }}
  ports:
    {{- range .Values.ports }}
    - name: {{ .name }}
      port: {{ .port }}
      targetPort: {{ .name }}
    {{- end }}
{{- end }}
