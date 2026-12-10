{{- define "fleetman-lib.pdb" -}}
{{- with .Values.pdb }}
{{- if .enabled }}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ include "fleetman-lib.fullname" $ }}
  labels:
    {{- include "fleetman-lib.labels" $ | nindent 4 }}
spec:
  minAvailable: {{ .minAvailable }}
  selector:
    matchLabels:
      {{- include "fleetman-lib.selectorLabels" $ | nindent 6 }}
{{- end }}
{{- end }}
{{- end }}
