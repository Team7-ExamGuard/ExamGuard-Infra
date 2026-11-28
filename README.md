# ExamGuard-Infra

ExamGuard 온프레미스 Kubernetes 클러스터(Control Plane 3 + Worker 3)를 구축하는 스크립트와 문서.
물리 호스트 3대에 KVM VM을 2대씩 올려 노드 6대를 만든다. IP와 장비 정보는 [docs/network.md](docs/network.md) 참고.

```
hosts/   물리 호스트 설정 (br0, NetworkManager, VM 생성)
nodes/   VM 노드 공통 준비 (containerd, kubeadm)
scripts/ 진행 상황 점검, 장애 복구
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

kube-vip(API VIP), kubeadm init/join, Calico — 작성 예정.

## 저장소에 올리지 않는 것

- 비밀번호(`VM_PW`는 실행할 때 환경 변수로 지정)
- kubeconfig(`admin.conf`), `kubeadm join` 토큰, 인증서 키
