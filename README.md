# ExamGuard-Infra

ExamGuard 온프레미스 Kubernetes 클러스터(Control Plane 3 + Worker 3)를 구축하는 스크립트와 문서.
물리 호스트 3대에 KVM VM을 2대씩 올려 노드 6대를 만든다. IP와 장비 정보는 [docs/network.md](docs/network.md) 참고.

```
hosts/   물리 호스트 설정 (br0, NetworkManager, VM 생성)
nodes/   VM 노드 준비(containerd, kubeadm)와 클러스터 구성 파일(kubeadm, kube-vip, Calico)
scripts/ 진행 상황 점검, 장애 복구
cluster/ 클러스터에 올리는 구성 요소 설정 (CoreDNS, MetalLB, Gateway, CloudNativePG, ArgoCD)
docs/    네트워크 구성
```

## 진행 상황 점검

호스트 3대에서 각각 실행한다(읽기 전용). 호스트 → 자기 VM 2대 → 클러스터 순서로 확인하고, 처음 실패한 단계를 알려준다.

```bash
bash scripts/check.sh
```

남은 작업은 Notion ExamGuard › Infra 페이지에서 관리한다.

## 구축 순서

### 1. KVM 설치 (호스트 3대)

```bash
sudo apt update && sudo apt install -y qemu-system-x86 qemu-utils \
  libvirt-daemon-system libvirt-clients virtinst virt-manager cloud-image-utils \
  && sudo usermod -aG libvirt $USER \
  && echo 'export LIBVIRT_DEFAULT_URI=qemu:///system' >> ~/.bashrc
```

다시 로그인한 뒤 확인한다.

```bash
virsh list --all                       # sudo 없이 빈 표가 나오면 정상
sudo virt-host-validate qemu | head -3 # 세 줄 모두 PASS
```

> `qemu-kvm`은 별칭 패키지라 배포판에 따라 설치가 거부된다. 실제 패키지 이름 `qemu-system-x86`을 사용한다.

### 2. br0 브리지 (호스트 3대)

```bash
sudo cp hosts/no-auto-default.conf hosts/unmanaged-vnet.conf /etc/NetworkManager/conf.d/

sudo bash hosts/setup-br0.sh eno1            192.168.1.101 "netplan-eno1"        # desktop
sudo bash hosts/setup-br0.sh enx00e04c6802d2 192.168.1.102 "Wired connection 2"  # laptop-1
sudo bash hosts/setup-br0.sh enx00e04c681da3 192.168.1.103 "Wired connection 2"  # laptop-2
```

세 번째 인자는 `nmcli device`에서 확인한 기존 유선 연결 이름이다. 30초 뒤 확인한다.

```bash
ip -br -4 a show br0          # br0 UP 192.168.1.10x/24
nmcli con show --active       # br0, br0-port만 있고 기존 유선 연결은 없어야 함
ping -c 2 192.168.1.101; ping -c 2 192.168.1.102; ping -c 2 192.168.1.103
```

> `unmanaged-vnet.conf`가 없으면 NetworkManager가 재시작될 때(자동 업데이트 등) VM 랜카드 `vnet*`이 br0에서 빠져 VM 네트워크가 끊긴다. 이미 끊겼다면 맥북에서 `bash scripts/fix-vnet.sh`를 실행한다(설정 설치 + `vnet*` 재연결, 호스트마다 sudo 비밀번호 입력).

> desktop 내장 랜카드(Intel I219-V, e1000e 드라이버)는 TSO·GSO(큰 패킷 분할을 랜카드에 맡기는 기능)가 켜져 있으면 `Detected Hardware Unit Hang`으로 멈출 수 있다(11/28 23:50~11/30 09:21 desktop·cp1·w1 끊김). desktop에서 끈다. 첫 줄은 지금 바로, 둘째 줄은 재부팅 후에도 유지되게 한다.
>
> ```bash
> sudo ethtool -K eno1 tso off gso off
> sudo nmcli con modify br0-port ethtool.feature-tso off ethtool.feature-gso off
> ```

### 3. VM 생성 (호스트 3대)

```bash
sudo wget -O /var/lib/libvirt/images/noble-base.img \
  https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
export VM_PW=원하는비밀번호

# desktop
sudo -E bash hosts/make-vm.sh cp1 192.168.1.11 4 8 40
sudo -E bash hosts/make-vm.sh w1  192.168.1.21 8 32 100
# laptop-1
sudo -E bash hosts/make-vm.sh cp2 192.168.1.12 4 8 40
sudo -E bash hosts/make-vm.sh w2  192.168.1.22 6 16 60
# laptop-2
sudo -E bash hosts/make-vm.sh cp3 192.168.1.13 4 8 40
sudo -E bash hosts/make-vm.sh w3  192.168.1.23 6 16 60
```

1분 뒤 확인한다.

```bash
ssh ubuntu@192.168.1.11 'hostname; cloud-init status --wait'   # status: done
ssh ubuntu@192.168.1.11 'for ip in 12 13 21 22 23; do ping -c 1 -W 1 192.168.1.$ip >/dev/null && echo ".$ip OK" || echo ".$ip 실패"; done'
```

### 4. 노드 준비 (VM 6대)

각 호스트에서 자기 VM 2대에 실행한다. 아래는 desktop 기준이다.

```bash
for vm in 192.168.1.11 192.168.1.21; do
  (scp -q nodes/prep-node.sh ubuntu@$vm:/tmp/ && ssh ubuntu@$vm 'sudo bash /tmp/prep-node.sh') > ~/prep-$vm.log 2>&1 &
done; wait; tail -n 1 ~/prep-*.log
```

정상이면 VM마다 `== cp1 완료 | kubeadm v1.36.x | 2.x.x | SystemdCgroup=1`이 출력된다.

### 5. 클러스터 구성

#### 5-1. 첫 CP (cp1)

cp1에 `nodes/` 파일을 복사한 뒤 root로 실행한다.

kube-vip(API VIP `192.168.1.10`)를 static Pod로 둔다. init 도중에는 `admin.conf`에 아직 권한이 없으므로 `super-admin.conf`를 잠시 마운트하고, init이 끝나면 되돌린다.

```bash
cp kube-vip.yaml /etc/kubernetes/manifests/
sed -i 's#path: /etc/kubernetes/admin.conf#path: /etc/kubernetes/super-admin.conf#' /etc/kubernetes/manifests/kube-vip.yaml
kubeadm init --config kubeadm-config.yaml --upload-certs | tee /root/kubeadm-init.log
sed -i 's#super-admin.conf#admin.conf#' /etc/kubernetes/manifests/kube-vip.yaml
```

`kubeadm-config.yaml`은 API 주소를 VIP로, Pod 대역을 `10.244.0.0/16`으로 지정한다(공유기 `192.168.x`와 겹치지 않게).

Calico(v3.33.1, tigera-operator)를 설치한다. `calico-custom-resources.yaml`은 공식 예제에서 IP 풀만 `10.244.0.0/16`으로 바꾼 것이다(VXLANCrossSubnet).

```bash
export KUBECONFIG=/etc/kubernetes/admin.conf
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/v3_projectcalico_org.yaml
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/tigera-operator.yaml
kubectl create -f calico-custom-resources.yaml
watch kubectl get tigerastatus   # 모든 줄 AVAILABLE=True
```

#### 5-2. 나머지 노드 join

init 때 받은 토큰은 24시간, 인증서 업로드는 2시간 뒤 만료되므로 cp1에서 새로 발급한다. 출력값은 비밀이므로 저장소·문서에 남기지 않는다.

```bash
# cp1
sudo kubeadm token create --ttl 3h --print-join-command   # Worker용 join 명령 (토큰 + CA 지문)
sudo kubeadm init phase upload-certs --upload-certs      # 마지막 줄이 certificate-key (2시간 유효)
```

CP(cp2 → cp3, **한 대씩**): kube-vip 매니페스트를 먼저 두고 join한다. join된 CP에는 처음부터 `admin.conf`가 있으므로 매니페스트를 그대로 쓴다.

```bash
sudo cp kube-vip.yaml /etc/kubernetes/manifests/
sudo <위 join 명령> --control-plane --certificate-key <certificate-key>
```

Worker(w1~w3, 동시에 가능):

```bash
sudo <위 join 명령>
```

확인(cp1):

```bash
export KUBECONFIG=/etc/kubernetes/admin.conf
sudo -E kubectl get nodes                      # 6대 Ready
sudo -E kubectl -n kube-system get pods | grep -E 'etcd|kube-vip'   # 각각 3개
```

실패한 노드는 `sudo kubeadm reset -f` 후 다시 join한다.

물리 장비 라벨: CP·Worker 이름은 VM 단위라, 같은 장비의 VM 2대(예: cp2·w2)에 Pod가 몰려도 배치 규칙이 막지 못한다. 노드마다 어느 물리 장비에 있는지 `topology.kubernetes.io/zone` 라벨을 붙이고, CP에도 뜨는 CoreDNS는 이 라벨 기준으로 장비마다 1개씩 둔다(kubeadm 기본값 2개 → 3개). `kubeadm upgrade` 뒤에는 CoreDNS가 기본값으로 돌아갈 수 있으므로 patch를 다시 적용한다.

```bash
sudo -E kubectl label node cp1 w1 topology.kubernetes.io/zone=desktop
sudo -E kubectl label node cp2 w2 topology.kubernetes.io/zone=laptop-1
sudo -E kubectl label node cp3 w3 topology.kubernetes.io/zone=laptop-2
sudo -E kubectl get nodes -L topology.kubernetes.io/zone
sudo -E kubectl -n kube-system patch deployment coredns --patch-file cluster/coredns/spread-patch.yaml
sudo -E kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide   # 3개, 장비마다 1개
```

#### 5-3. MetalLB (LoadBalancer 외부 IP)

`LoadBalancer` Service에 공유기 내부망 IP(`192.168.1.200~.220`)를 붙여 클러스터 밖에서 접속할 수 있게 한다. L2 모드라 담당 노드가 ARP로 IP를 알린다. kube-proxy가 기본 모드(iptables)이므로 `strictARP` 설정은 필요 없다. 공유기 DHCP 범위는 이 대역과 겹치지 않게 `.150~.199`로 둔다.

```bash
kubectl apply -f https://raw.githubusercontent.com/metallb/metallb/v0.16.2/config/manifests/metallb-native.yaml
kubectl -n metallb-system wait --for=condition=Ready pod --all --timeout=180s   # controller 1 + speaker 6
kubectl apply -f cluster/metallb/ip-pool.yaml   # webhook 에러가 나면 30초 뒤 다시
```

확인: 테스트용 Service에 `.200`이 붙고 호스트에서 접속되면 정상이다.

```bash
kubectl create deployment lb-test --image=nginx --replicas=2
kubectl expose deployment lb-test --type=LoadBalancer --port=80
kubectl get svc lb-test                       # EXTERNAL-IP 192.168.1.200
curl -s http://192.168.1.200 | grep title     # 호스트에서: Welcome to nginx!
kubectl delete svc,deployment lb-test
```

#### 5-4. Gateway API (Envoy Gateway)

입구를 하나(`192.168.1.200:80`)로 두고 경로로 서비스를 나눈다(`/` → FE, `/api` → BE). 화면과 API가 같은 주소라 CORS 설정이 필요 없다. 구현체는 트레이스(OpenTelemetry)를 기본 지원하는 Envoy Gateway를 쓴다.

`cluster/gateway/gateway.yaml`에는 GatewayClass `eg`, Gateway `examguard`(모든 namespace의 HTTPRoute 허용)와 Envoy Service IP를 MetalLB `.200`으로 고정하는 `EnvoyProxy`가 들어 있다. EnvoyProxy는 Envoy 프록시를 3개로 늘려 물리 장비(`topology.kubernetes.io/zone`, 5-2)마다 1개씩 둔다. 프록시가 한 장비에만 있으면 그 장비가 꺼질 때 외부 접속이 끊긴다. Envoy Service는 `externalTrafficPolicy: Local`(기본값)이라 MetalLB가 프록시가 떠 있는 노드에서만 `.200`을 알리므로, 장비 하나가 꺼져도 남은 노드가 이어받는다.

```bash
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 | bash   # helm 설치 (cp 노드)
helm install eg oci://docker.io/envoyproxy/gateway-helm --version v1.10.0 -n envoy-gateway-system --create-namespace
kubectl wait --timeout=5m -n envoy-gateway-system deployment/envoy-gateway --for=condition=Available
kubectl apply -f cluster/gateway/gateway.yaml
kubectl -n envoy-gateway-system get gateway examguard   # ADDRESS 192.168.1.200, PROGRAMMED True
```

서비스는 HTTPRoute의 `parentRefs`로 이 Gateway를 가리킨다.

```yaml
parentRefs:
  - name: examguard
    namespace: envoy-gateway-system
```

확인: `/api`와 나머지를 서로 다른 Service로 보내는 HTTPRoute를 만들고, 호스트에서 `curl http://192.168.1.200/`과 `/api/...`가 각각 다른 응답을 주면 정상이다.

#### 5-5. 스토리지 (local-path-provisioner)

PVC 요청이 오면 Pod가 배치된 노드의 `/opt/local-path-provisioner/` 아래에 디렉터리를 만들어 PV로 연결한다. 데이터가 그 노드에 묶이므로 노드 장애 시 다른 노드로 옮길 수 없고, DB 데이터 보호는 CloudNativePG 복제(Primary·Standby를 서로 다른 Worker에 배치)로 한다.

- `volumeBindingMode: WaitForFirstConsumer`: Pod 배치 노드가 정해진 뒤 그 노드에 PV를 만든다
- `reclaimPolicy: Delete`: PVC를 지우면 노드의 데이터 디렉터리도 지워진다

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.37/deploy/local-path-storage.yaml
kubectl -n local-path-storage wait --for=condition=Available deployment/local-path-provisioner --timeout=120s
kubectl patch storageclass local-path -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
kubectl get storageclass   # local-path (default)
```

확인: 1Gi PVC를 쓰는 Pod가 파일을 쓰고, Pod를 지웠다 다시 만들어도 파일이 남아 있으면 정상이다. PVC는 Pod가 생기기 전까지 `Pending`이다.

#### 5-6. DB (CloudNativePG)

CloudNativePG 오퍼레이터가 PostgreSQL을 Primary 1 + Standby 1로 운영한다. Standby는 스트리밍 복제로 Primary를 따라가고, Primary가 죽으면 오퍼레이터가 Standby를 승격하고 `examguard-db-rw` Service를 새 Primary로 돌린다. BE는 항상 `examguard-db-rw`로 접속하면 된다.

`cluster/cnpg/examguard-db.yaml`:

- PostgreSQL 16(로컬 docker compose·BE CI와 같은 메이저), DB·사용자 `examguard`, 5Gi `local-path`
- 동기 복제(`dataDurability: preferred`): 커밋을 Standby에도 기록한 뒤 응답한다. Standby가 죽어 있으면 Primary 혼자 계속 받는다
- `podAntiAffinityType: required`: 두 인스턴스를 서로 다른 Worker에 둔다
- 접속 Secret `examguard-db-app`(username·password·jdbc-uri)은 오퍼레이터가 만든다
- `inheritedMetadata`: Pod에 수집 어노테이션을 붙여 DB 메트릭(`metrics` 포트 9187)을 Mimir로 보낸다. 수집기는 GitOps 저장소 `apps/prometheus.yaml`(Prometheus Agent)

```bash
kubectl apply --server-side -f https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.2/cnpg-1.30.2.yaml
kubectl -n cnpg-system rollout status deployment cnpg-controller-manager --timeout=180s
kubectl apply -f cluster/cnpg/examguard-db.yaml
kubectl -n examguard get cluster examguard-db -w   # STATUS: Cluster in healthy state, READY 2
```

`kubectl cnpg` 플러그인(cp 노드)으로 복제 상태를 본다.

```bash
curl -fsSLO https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v1.30.2/kubectl-cnpg_1.30.2_linux_x86_64.deb
sudo dpkg -i kubectl-cnpg_1.30.2_linux_x86_64.deb
kubectl cnpg status examguard-db -n examguard   # Primary 1 + Standby 1, Replication: streaming, sync
```

확인: 두 Pod가 서로 다른 Worker에 있고(`kubectl -n examguard get pods -o wide`), `cnpg status`에서 Standby가 `streaming`·`quorum`(동기)이면 정상이다. 스키마·시드는 BE가 처음 시작할 때 Flyway가 넣는다.

#### 5-7. ArgoCD (GitOps 배포)

ArgoCD가 [ExamGuard-GitOps](https://github.com/Team7-ExamGuard/ExamGuard-GitOps) 저장소의 `main`을 지켜보며 클러스터를 그 상태로 맞춘다. ArgoCD 자신과 그보다 먼저 설치하는 구성 요소(5-1~5-6)는 이 저장소에서, 서비스·관측 스택은 GitOps 저장소에서 관리한다.

`cluster/argocd/values.yaml`: ArgoCD를 HTTP로 서빙(`server.insecure`, TLS 없이 Gateway가 80으로 받음), SSO용 dex는 끈다. 각 컴포넌트 Pod에 수집 어노테이션을 달아 Prometheus Agent가 `metrics` 포트를 Mimir로 보낸다.
`cluster/argocd/httproute.yaml`: UI를 Gateway에 호스트 이름 `argocd.examguard.internal`로 연결한다. 같은 `192.168.1.200`을 쓰지만 이름이 붙은 규칙이 우선하므로 서비스(`/`, `/api`)와 겹치지 않는다.

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update
helm install argocd argo/argo-cd --version 10.20.2 -n argocd --create-namespace \
  -f https://raw.githubusercontent.com/Team7-ExamGuard/ExamGuard-Infra/main/cluster/argocd/values.yaml
kubectl -n argocd wait --for=condition=Ready pod --all --timeout=300s   # 6개 (dex 제외)
kubectl apply -f https://raw.githubusercontent.com/Team7-ExamGuard/ExamGuard-Infra/main/cluster/argocd/httproute.yaml
```

ArgoCD 자신은 GitOps가 아니라 이 저장소에서 helm으로 관리한다. `values.yaml`을 바꿨으면 같은 버전으로 `helm upgrade`한다(Pod가 다시 뜨는 1~2분 동안 UI·동기화가 멈춘다).

```bash
helm upgrade argocd argo/argo-cd --version 10.20.2 -n argocd \
  -f https://raw.githubusercontent.com/Team7-ExamGuard/ExamGuard-Infra/main/cluster/argocd/values.yaml
```

UI 접속: 이름이 DNS에 없으므로 접속할 기기의 `/etc/hosts`에 등록한다. 첫 admin 비밀번호로 로그인해 바꾼 뒤 초기 Secret을 지운다.

```bash
echo "192.168.1.200 argocd.examguard.internal" | sudo tee -a /etc/hosts   # 맥북
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
# http://argocd.examguard.internal 로그인 → User Info → UPDATE PASSWORD
kubectl -n argocd delete secret argocd-initial-admin-secret
```

> macOS 크롬은 "로컬 네트워크" 허가가 없으면 `192.168.1.x`에 접속하지 못한다(시스템 설정 → 개인정보 보호 및 보안 → 로컬 네트워크).

서비스 배포: 차트가 참조하는 Secret을 먼저 만든다(값은 Git에 올리지 않음). DB 접속 정보 `examguard-db-app`은 CloudNativePG가 만든 것을 그대로 쓴다.

```bash
kubectl create secret generic examguard-jwt -n examguard --from-literal=JWT_SECRET="$(openssl rand -base64 48)"
```

GitOps 저장소의 app-of-apps 루트를 한 번 적용하면, 루트가 GitOps 저장소 `apps/`의 Application(서비스 `examguard` 등)을 만들고 자동 동기화한다. 경로는 모두 GitOps 저장소 기준이다(차트 `charts/examguard/`, Application `apps/examguard.yaml`).

```bash
kubectl apply -f https://raw.githubusercontent.com/Team7-ExamGuard/ExamGuard-GitOps/main/bootstrap/root.yaml
kubectl -n argocd get applications   # root, examguard 모두 Synced·Healthy
```

확인: `kubectl -n examguard scale deploy/examguard-backend --replicas=1` 후 몇 초 안에 3개로 돌아오면(self-heal) 정상이다. 이후 배포·변경은 GitOps 저장소에 push로만 하고 `helm upgrade`·`kubectl edit`은 쓰지 않는다.

> cp 노드 홈의 `~/.kube`·`~/.cache/helm`이 root 소유면(예전에 `sudo -E kubectl`·`sudo -E helm`을 쓴 경우) `permission denied`가 난다. `mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config && sudo chown -R $(id -u):$(id -g) ~/.kube ~/.cache/helm`로 고친다.

## 저장소에 올리지 않는 것

- 비밀번호(`VM_PW`는 실행할 때 환경 변수로 지정)
- kubeconfig(`admin.conf`), `kubeadm join` 토큰, 인증서 키
