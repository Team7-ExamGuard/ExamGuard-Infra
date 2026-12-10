#!/bin/bash
# 인프라 진행 상황 점검 (Notion Plan 3~4주차 항목 기준, 읽기 전용)
# 사용법: bash scripts/check.sh            ← 물리 호스트에서 실행 (sudo 불필요)
#         VMS="cp1 w1" bash scripts/check.sh  ← 점검할 VM을 직접 지정
# 호스트 자신 → 자기 VM 2대 → (자기 CP를 통해) 클러스터 전체 순서로 확인한다.
# 각 호스트의 SSH 키는 자기 VM에만 등록돼 있으므로 VM 점검은 호스트마다 실행해야 한다.
set -u
declare -A IP=([cp1]=192.168.1.11 [cp2]=192.168.1.12 [cp3]=192.168.1.13
               [w1]=192.168.1.21 [w2]=192.168.1.22 [w3]=192.168.1.23)
VIP=192.168.1.10
SSH="ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new"
PASS=0; FAIL=0; STAGE=""; NEXT=""

stage() { STAGE=$1; printf '\n\033[1m%s\033[0m\n' "$1"; }
ok()    { printf '  ✅ %s\n' "$1"; PASS=$((PASS+1)); }
ng()    { printf '  ❌ %s\n' "$1"; FAIL=$((FAIL+1)); [ -n "$NEXT" ] || NEXT=$STAGE; }
info()  { printf '  ·  %s\n' "$1"; }
chk()   { if [ "$2" = 1 ]; then ok "$1"; else ng "$1"; fi; }   # chk 설명 0|1
ge()    { [ "${1:-0}" -ge "$2" ] 2>/dev/null && echo 1 || echo 0; }

# ── 1. 호스트 ────────────────────────────────────────────────
stage "[11/23] 호스트: KVM · br0"
chk "/dev/kvm 존재"                          "$([ -e /dev/kvm ] && echo 1 || echo 0)"
chk "virsh 사용 가능 (libvirt 그룹)"           "$(virsh -c qemu:///system list >/dev/null 2>&1 && echo 1 || echo 0)"
BR=$(ip -br -4 a show br0 2>/dev/null)
chk "br0 UP + IP ($(awk '{print $3}' <<<"$BR"))" "$(grep -q UP <<<"$BR" && grep -q '192.168.1.10[1-3]' <<<"$BR" && echo 1 || echo 0)"
chk "no-auto-default.conf 설치"              "$([ -f /etc/NetworkManager/conf.d/no-auto-default.conf ] && echo 1 || echo 0)"
chk "게이트웨이 ping"                         "$(ping -c1 -W1 192.168.1.1 >/dev/null 2>&1 && echo 1 || echo 0)"

# ── 2. 이 호스트의 VM ─────────────────────────────────────────
VMS=${VMS:-$(virsh -c qemu:///system list --all --name 2>/dev/null | grep -E '^(cp|w)[1-3]$' | xargs)}
stage "[11/23] VM 생성: ${VMS:-(없음)}"
[ -n "$VMS" ] || ng "이 호스트에 cp*/w* VM이 없음"
for vm in $VMS; do
  ip=${IP[$vm]}
  st=$(virsh -c qemu:///system domstate "$vm" 2>/dev/null)
  auto=$(virsh -c qemu:///system dominfo "$vm" 2>/dev/null | awk '/Autostart/{print $2}')
  chk "$vm 실행 중 ($st), 자동 시작 ($auto)" "$([ "$st" = running ] && [ "$auto" = enable ] && echo 1 || echo 0)"
  chk "$vm ping $ip"  "$(ping -c1 -W1 "$ip" >/dev/null 2>&1 && echo 1 || echo 0)"
done

stage "[11/24] 노드 준비 (prep-node.sh)"
for vm in $VMS; do
  ip=${IP[$vm]}
  R=$($SSH ubuntu@"$ip" 'bash -s' 2>/dev/null <<'EOT'
echo "ci=$(cloud-init status 2>/dev/null | awk '{print $2}')"
echo "swap=$(swapon --noheadings | wc -l)"
echo "mods=$(lsmod | grep -cE '^(overlay|br_netfilter) ')"
echo "fwd=$(sysctl -n net.ipv4.ip_forward)"
echo "kubeadm=$(kubeadm version -o short 2>/dev/null)"
echo "ctrd=$(systemctl is-active containerd 2>/dev/null)"
echo "cg=$(grep -c 'SystemdCgroup = true' /etc/containerd/config.toml 2>/dev/null)"
echo "hold=$(apt-mark showhold 2>/dev/null | grep -cE '^(kubelet|kubeadm|kubectl|containerd.io)$')"
echo "kubelet=$(systemctl is-active kubelet 2>/dev/null)"
echo "joined=$([ -f /etc/kubernetes/kubelet.conf ] && echo 1 || echo 0)"
EOT
)
  if [ -z "$R" ]; then ng "$vm SSH 접속 실패 (ubuntu@$ip)"; continue; fi
  v() { sed -n "s/^$1=//p" <<<"$R"; }
  chk "$vm cloud-init $(v ci)"                         "$([ "$(v ci)" = done ] && echo 1 || echo 0)"
  chk "$vm swap 꺼짐"                                   "$([ "$(v swap)" = 0 ] && echo 1 || echo 0)"
  chk "$vm overlay·br_netfilter, ip_forward=1"          "$([ "$(v mods)" = 2 ] && [ "$(v fwd)" = 1 ] && echo 1 || echo 0)"
  chk "$vm kubeadm $(v kubeadm)"                        "$([ -n "$(v kubeadm)" ] && echo 1 || echo 0)"
  chk "$vm containerd $(v ctrd), SystemdCgroup=$(v cg)" "$([ "$(v ctrd)" = active ] && [ "$(v cg)" = 1 ] && echo 1 || echo 0)"
  chk "$vm 패키지 버전 고정 $(v hold)/4"                 "$([ "$(v hold)" = 4 ] && echo 1 || echo 0)"
  info "$vm kubelet=$(v kubelet), 클러스터 참여=$(v joined)  (init/join 전엔 activating이 정상)"
done

# ── 3. 클러스터 (이 호스트의 CP를 통해 조회) ────────────────────
CP=$(tr ' ' '\n' <<<"$VMS" | grep '^cp' | head -1)
D=""
if [ -n "$CP" ]; then
  D=$($SSH ubuntu@"${IP[$CP]}" 'sudo bash -s' 2>/dev/null <<'EOT'
export KUBECONFIG=/etc/kubernetes/admin.conf
[ -f $KUBECONFIG ] || exit 0
k() { kubectl --request-timeout=8s "$@" 2>/dev/null; }
echo '## nodes';  k get nodes --no-headers
echo '## pods';   k get pods -A --no-headers
echo '## crds';   k get crd -o name
echo '## sc';     k get sc --no-headers
echo '## gwc';    k get gatewayclass --no-headers
echo '## pool';   k get ipaddresspools.metallb.io -A --no-headers
echo '## pg';     k get clusters.postgresql.cnpg.io -A --no-headers
echo '## apps';   k get applications.argoproj.io -A --no-headers
echo '## hpa';    k get hpa -A --no-headers
echo '## top';    k top nodes --no-headers
echo '## cidr';   { k get ippools.projectcalico.org -o jsonpath='{.items[*].spec.cidr}' || k get ippools.crd.projectcalico.org -o jsonpath='{.items[*].spec.cidr}'; }; echo
echo '## kvip';   grep -o 'super-admin.conf\|admin.conf' /etc/kubernetes/manifests/kube-vip.yaml 2>/dev/null | head -1
EOT
)
fi
sec()  { awk -v s="## $1" '$0==s{f=1;next} /^## /{f=0} f' <<<"$D"; }
pods() { sec pods | awk -v p="$1" '($1"/"$2) ~ p && $4=="Running"' | wc -l; }   # 실행 중 Pod 수
crd()  { sec crds | grep -q "$1" && echo 1 || echo 0; }

stage "[11/24] API VIP · 첫 CP · CNI"
VIPOK=$([ "$(curl -sk --max-time 3 https://$VIP:6443/livez)" = ok ] && echo 1 || echo 0)
chk "kube-vip VIP $VIP:6443 /livez 응답" "$VIPOK"
if [ -z "$D" ]; then
  # VIP가 응답하면 클러스터는 이미 있고, 이 호스트의 CP만 아직 join 전
  [ "$VIPOK" = 1 ] && stage "[11/25] HA 클러스터 · MetalLB · Gateway API"
  ng "${CP:-CP} 아직 클러스터 참여 전 (admin.conf 없음) → 클러스터 항목은 cp1이 있는 desktop에서 확인"
else
  NODES=$(sec nodes); NN=$(grep -c . <<<"$NODES"); CIDR=$(sec cidr | xargs)
  chk "kube-vip Pod 실행 $(pods 'kube-system/kube-vip')"           "$(ge "$(pods 'kube-system/kube-vip')" 1)"
  chk "$CP manifest가 admin.conf 사용 ($(sec kvip))"                "$([ "$(sec kvip)" = admin.conf ] && echo 1 || echo 0)"
  chk "calico-node 전 노드 실행 $(pods 'calico-node')/$NN"          "$(ge "$(pods 'calico-node')" "$NN")"
  chk "Pod CIDR $CIDR (공유기 192.168.x와 겹치지 않음)"              "$([ -n "$CIDR" ] && ! grep -q '^192\.168\.' <<<"$CIDR" && echo 1 || echo 0)"

  stage "[11/25] HA 클러스터 · MetalLB · Gateway API"
  chk "노드 Ready $(awk '$2=="Ready"' <<<"$NODES" | wc -l)/6"       "$(ge "$(awk '$2=="Ready"' <<<"$NODES" | wc -l)" 6)"
  chk "Control Plane $(grep -c control-plane <<<"$NODES")/3"        "$(ge "$(grep -c control-plane <<<"$NODES")" 3)"
  chk "etcd 멤버 $(pods 'kube-system/etcd-')/3"                      "$(ge "$(pods 'kube-system/etcd-')" 3)"
  chk "kube-vip Pod $(pods 'kube-system/kube-vip')/3"               "$(ge "$(pods 'kube-system/kube-vip')" 3)"
  chk "MetalLB controller + IPAddressPool"                          "$([ "$(pods 'metallb-system/controller')" -ge 1 ] && [ -n "$(sec pool)" ] && echo 1 || echo 0)"
  chk "Gateway API CRD + GatewayClass ($(sec gwc | awk '{print $1}' | xargs))" "$([ "$(crd gateways.gateway.networking.k8s.io)" = 1 ] && [ -n "$(sec gwc)" ] && echo 1 || echo 0)"
  info "수동 확인: CP 1대 끄고 kubectl get nodes 동작 여부"

  stage "[11/26] 스토리지 · DB"
  chk "local-path StorageClass"                     "$(sec sc | grep -q local-path && echo 1 || echo 0)"
  chk "CloudNativePG 오퍼레이터"                     "$(ge "$(pods 'cnpg')" 1)"
  PG=$(sec pg)
  chk "PG 클러스터 healthy ($(awk '{print $1}' <<<"$PG" | xargs))" "$(grep -qi healthy <<<"$PG" && echo 1 || echo 0)"

  stage "[11/27] ArgoCD · 서비스 배포"
  APPS=$(sec apps)
  chk "argocd-server 실행"                           "$(ge "$(pods 'argocd/argocd-server')" 1)"
  chk "Application Synced+Healthy $(grep -c 'Synced.*Healthy' <<<"$APPS")/$(grep -c . <<<"$APPS")" \
      "$([ -n "$APPS" ] && ! grep -v -q 'Synced.*Healthy' <<<"$APPS" && echo 1 || echo 0)"
  info "수동 확인: Gateway 주소로 로그인 → 응시 → 답안 저장"

  stage "[후순위] metrics-server · HPA"
  chk "kubectl top nodes 동작"                       "$([ -n "$(sec top)" ] && echo 1 || echo 0)"
  chk "HPA 존재"                                     "$([ -n "$(sec hpa)" ] && echo 1 || echo 0)"

  stage "[12/01~02] 관측성 (LGTM)"
  for c in seaweedfs mimir loki tempo grafana prometheus-server vector otel-collector otel-events; do chk "$c 실행" "$(ge "$(pods "$c")" 1)"; done
fi

printf '\n결과: ✅ %d  ❌ %d\n' "$PASS" "$FAIL"
[ -n "$NEXT" ] && printf '지금 할 단계: %s\n' "$NEXT" || echo "모든 항목 통과"
