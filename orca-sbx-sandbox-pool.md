# Chạy Orca với pool sandbox `sbx` — tách control plane khỏi workload

Hướng dẫn dựng setup nhiều session Claude Code song song bằng Orca, mỗi worktree chạy trong một Docker Sandbox (`sbx`) riêng, có cap tài nguyên, tự đánh thức khi cần và tự ngủ khi rảnh.

---

## 1. Vấn đề và nguyên nhân gốc

**Triệu chứng:** chạy nhiều session Claude Code trong *một* sandbox chung; khi vài session cùng chạy full test suite Django, Orca treo cứng — không xem được status, không gửi được lệnh stop, phải restart `sbx daemon`.

**Nguyên nhân:**

- `sbx create` mặc định **`--cpus 0` = dùng toàn bộ CPU của host**, `--memory` mặc định 50% RAM host (tối đa 32 GiB).
- Khi chạm memory limit, tiến trình trong microVM bị **OOM-kill thẳng, không có "soft landing"**.
- Gộp mọi session vào một VM nghĩa là chúng chia chung **một cgroup RAM và một kênh điều khiển duy nhất**. VM thrash hoặc OOM → guest agent chết theo → Orca mất đường điều khiển.

Setup cũ (1 sandbox / session) không chết cứng vì mỗi VM tự chịu hậu quả của mình, control plane vẫn còn.

> **Nguyên tắc:** tầng điều khiển không được nằm chung định mệnh với tầng workload.

**Chẩn đoán 30 giây khi treo** — chạy trên host:

```bash
sbx ls
sbx daemon status
```

- sbx trả lời, Orca im → nghẽn ở Orca/IPC
- sbx cũng treo → host bị đói CPU

---

## 2. Kiến trúc mục tiêu

| Tầng | Chạy ở đâu | Chết thì sao |
|---|---|---|
| Control plane (Orca) | Host, hoặc `orca serve` trên máy always-on | Không bao giờ chết vì test |
| Provisioner (`sandboxd`) | Host | Tạo/khởi động/dừng sandbox |
| Workload (1 sandbox / worktree) | microVM riêng, cap CPU/RAM | Chết một cái, các cái khác sống |

**Không bao giờ đặt Orca bên trong sandbox.** Nếu Orca nằm trong VM thì quay lại đúng bài toán cũ.

Khuyến nghị: chạy `orca serve --pairing-address <tailscale-ip>` trên một máy always-on (Mac mini, VPS, laptop cũ), pair laptop + điện thoại qua Tailscale. Vừa cô lập control plane, vừa giải quyết luôn nhu cầu thao tác từ điện thoại.

---

## 3. Mảnh ghép then chốt: `sbx setup ssh`

Chạy một lần trên host:

```bash
sbx setup ssh
```

Nó ghi **một block `Host *.sbx` duy nhất** vào `~/.ssh/config` cùng known_hosts được quản lý. Từ đó mọi sandbox SSH được ngay khi tồn tại, **hostname chính là tên sandbox**:

```bash
ssh box1.sbx
```

Không port TCP, không private key (block set `IdentityFile /dev/null`), auth qua Unix socket `sandboxd.sock` + Docker login.

Đây là thứ biến mỗi sandbox thành một **SSH target hợp lệ với Orca, tức thì**.

> Tính năng SSH của sbx còn experimental và command surface đã đổi vài lần. Kiểm tra `sbx version` trước khi làm theo.

---

## 4. Dựng pool sandbox

```bash
for i in 1 2 3; do
  git clone ~/repo ~/work/box$i          # mỗi box một .git riêng
  sbx create shell ~/work/box$i \
      --name box$i --cpus 4 -m 8g \
      -t myorg/django-agent:latest
  sbx stop box$i                          # để ngủ, lazy-start sẽ lo
done
sbx setup ssh
```

### Bốn quyết định quan trọng

**Cap tài nguyên tường minh.** Đây chính là chỗ vá lỗi gốc. Tổng cap phải chừa headroom cho host + Orca — 3 box × 4 CPU trên máy 16 core là ổn; đừng để tổng bằng số core host.

**Mỗi sandbox một thư mục host riêng.** Nếu nhiều sandbox cùng mount `~/repo`, các `git worktree add` sẽ ghi đồng thời vào chung một `.git` — nguồn corruption rất khó debug.

**Dùng kit `shell`, không phải `claude`.** Orca tự khởi chạy Claude Code qua SSH bên trong worktree, không cần entrypoint claude của sbx. Sandbox shell dễ boot headless hơn hẳn.

**Bake template.** Nếu mỗi sandbox phải `pip install -r requirements.txt`, cài Postgres, build node_modules thì khởi động mất vài phút. Dựng một sandbox mẫu thủ công (cài `claude`, deps Django, DB), rồi:

```bash
sbx template save proto myorg/django-agent:latest
```

### Auth cho Claude Code

Sandbox mới chưa login. Đưa credential vào global secrets store để mọi sandbox kế thừa:

```bash
sbx secret set ANTHROPIC_API_KEY
sbx secret ls
```

Không có bước này thì mỗi box mới sẽ bắt làm lại OAuth flow.

---

## 5. Lazy start: đánh thức sandbox đang stop

Orca không có khái niệm "sandbox đang stop" — nó chỉ biết SSH target sống hay chết. Nên đừng dạy Orca cách start; làm cho `ssh box1.sbx` **tự đánh thức sandbox trước khi kết nối**.

### `~/.ssh/config`

```sshconfig
# ĐẶT TRÊN block "Host *.sbx" mà `sbx setup ssh` sinh ra.
# Trong ssh_config, giá trị đầu tiên thắng.
Match host *.sbx exec "~/bin/sbx-up %h"
    ConnectTimeout 90
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 12h
    ServerAliveInterval 60

# (block Host *.sbx do sbx quản lý nằm dưới — đừng sửa,
#  nó bị ghi đè mỗi lần chạy lại `sbx setup ssh`)
```

`Match ... exec` chạy lệnh trước khi dial; ta mượn nó lấy *side effect*.

### `~/bin/sbx-up`

```bash
#!/usr/bin/env bash
# sbx-up <name>.sbx — idempotent, an toàn khi gọi song song
set -u
name="${1%.sbx}"

exec 9>"/tmp/sbx-up-$name.lock"; flock 9   # chống race khi Orca mở nhiều kết nối

state() { sbx ls --json | jq -r --arg n "$name" '.[]|select(.name==$n)|.status'; }

s=$(state)
[ -z "$s" ] && { echo "sandbox $name chưa tồn tại" >&2; exit 1; }

if [ "$s" != "running" ]; then
  # dọn stale master socket trước, nếu không connection sau sẽ TREO chứ không lỗi
  ssh -O exit -o ControlPath="$HOME/.ssh/cm-%r@%h:%p" "$1" 2>/dev/null || true
  sbx exec "$name" true >/dev/null 2>&1     # đồng bộ, tự boot VM
fi

mkdir -p ~/.sbx-leases && touch ~/.sbx-leases/"$name"
exit 0
```

Đừng quên `chmod +x ~/bin/sbx-up`.

> **Lưu ý:** `sbx` **không có lệnh `start`**. Vòng đời là `run` để khởi động, `ls` xem trạng thái, `stop` tạm dừng, `rm` xoá. `sbx exec <name> true` chạy đồng bộ và tự boot VM đang stop — đây là cách khởi động headless sạch nhất, đã xác nhận hoạt động.

---

## 6. Trị auto-stop khi idle

sbx coi **SSH connection là một "active session"** (`sbx rm` từ chối xoá khi sandbox có open attach, SSH connection, hoặc SFTP transfer đang chạy). Nghĩa là chỉ cần giữ một **SSH master socket** mở, sandbox sẽ không bị reap — đó là lý do có `ControlPersist 12h` ở trên.

### Rủi ro: bị reap giữa lúc chạy test

Agent đang chạy full suite 20 phút → bạn gập laptop → SSH master chết → sandbox không còn session → vài phút sau bị stop → **test chết giữa chừng, agent mất context**.

**Cách 1 — heartbeat có chọn lọc** (làm được ngay):

```bash
#!/usr/bin/env bash
# ~/bin/sbx-keepalive — chạy mỗi 60–120s qua launchd/systemd timer
find ~/.sbx-leases -type f -mmin -720 2>/dev/null | while read -r f; do
  sbx exec "$(basename "$f")" true >/dev/null 2>&1
done
```

`sbx-up` tự tạo lease khi đánh thức; lease hết hạn sau 12h thì box rơi trở lại trạng thái ngủ. Giữ được ích lợi của auto-stop mà không mất job đang chạy.

**Cách 2 — `orca serve` trên máy always-on** (sạch hơn): máy chủ Orca không ngủ nên SSH master không đứt, auto-stop chỉ kích hoạt khi thật sự không ai làm gì. Heartbeat khi đó chỉ còn là lớp phòng hờ.

> **Đừng tắt hẳn auto-stop.** Nó chính là cái reaper giữ ngân sách CPU/RAM của pool khỏi phình ra — thứ đã gây ra vấn đề ban đầu. Chỉ pin đúng những box đang làm việc.

### Nếu box vẫn chết dù có heartbeat

- Thử `sbx settings ls` xem có knob idle timeout không (chưa thấy trong docs, có thể chưa expose).
- Nếu chạy Docker Desktop trên cùng máy: đã có báo cáo microVM bị stop sau ~25–35 phút do **Resource Saver**, độc lập với logic idle của sbx. Tắt `useResourceSaver` trước khi debug chỗ khác.

---

## 7. Cấu hình phía Orca

1. **Settings → SSH** → thêm `box1.sbx`, `box2.sbx`, … → bấm **Test** từng cái. Chính lần Test này kích hoạt hook và đánh thức sandbox — đây là cách kiểm tra toàn chuỗi tốt nhất.
2. Tạo worktree → chọn box ở picker **Run on**.
3. Nếu box hiện ở hàng *setup-needed*, dùng **Set project location** ngay trong form create để trỏ tới `~/work/boxN`.

Docs Orca ghi rõ: disconnect **không** giết agent đang chạy, Orca tự reconnect và re-attach.

---

## 8. Giảm tải từ gốc

Sandbox có cap chỉ chặn thiệt hại. Muốn hết đau thì đừng chạy full suite trong session tương tác:

- Agent chỉ chạy test có mục tiêu: `pytest path::test`, `--last-failed`.
- Full suite đẩy sang CI hoặc một sandbox "test runner" chuyên dụng. Orca tích hợp GitHub Actions + notification về mobile nên vẫn xem kết quả trên điện thoại.
- Trong sandbox, bọc test bằng semaphore để không có hai suite chạy chồng:
  ```bash
  flock /tmp/suite.lock pytest ...
  ```
  Ghi vào `CLAUDE.md` rằng agent *chỉ* được chạy test qua `make test`.
- Tăng tốc suite: `--reuse-db`, `--no-migrations`, `-n 2` (đừng `-n auto` — auto nhìn thấy toàn bộ CPU của sandbox).
- Ưu tiên thấp cho test để guest agent luôn còn slot trả lời: `nice -n 19 ionice -c3 pytest ...`
- Chặn OOM kéo cả session đi:
  ```bash
  systemd-run --scope -p MemoryHigh=4G -p CPUQuota=200% pytest ...
  ```
  `MemoryHigh` throttle thay vì kill.

---

## 9. Checklist triển khai

- [ ] `sbx version` — xác nhận bản có hỗ trợ SSH
- [ ] `sbx secret set ANTHROPIC_API_KEY`
- [ ] Dựng sandbox mẫu, cài `claude` + deps → `sbx template save`
- [ ] Clone repo ra `~/work/boxN` riêng cho từng box
- [ ] `sbx create shell ... --cpus N -m Xg -t <template>` cho từng box
- [ ] `sbx setup ssh`
- [ ] Cài `~/bin/sbx-up` + `~/bin/sbx-keepalive`, `chmod +x`
- [ ] Thêm block `Match host *.sbx` vào `~/.ssh/config` (phía **trên** block do sbx quản lý)
- [ ] Đăng ký timer cho `sbx-keepalive` (launchd / systemd)
- [ ] Test: `sbx stop box1 && ssh box1.sbx echo ok` — phải tự boot và trả về `ok`
- [ ] Orca: Settings → SSH → thêm target → Test → tạo worktree
- [ ] Verify Orca **detect được `claude`** trên SSH host (đã có báo cáo nó chỉ thấy codex/opencode trên remote)

---

## 10. Các cạm bẫy đã biết

| Vấn đề | Biểu hiện | Xử lý |
|---|---|---|
| Stale ControlMaster socket | Orca kẹt ở "đang kết nối" vĩnh viễn | `ssh -O exit` trong `sbx-up` (đã có ở trên) |
| Không có `sbx start` | Script boot không chạy | Dùng `sbx exec <name> true` |
| Orca không thấy `claude` trên remote | Picker chỉ hiện codex/opencode | Verify sớm; bake `claude` vào template, đảm bảo có trong PATH |
| Nhiều box chung `.git` | Git corruption ngẫu nhiên | Mỗi box một clone riêng |
| Cap mặc định | `--cpus 0` = toàn bộ CPU host | Luôn set `--cpus` và `-m` tường minh |
| Docker Desktop Resource Saver | VM chết sau 25–35 phút dù có heartbeat | Tắt `useResourceSaver` |
| Cloud VM recipe của Orca | Còn sau cờ Experimental, schema đổi nhanh | Đi đường SSH target thủ công trước, tự động hoá sau |

---

## Phụ lục: phương án tự động hoá hoàn toàn (Cloud VM recipe)

Nếu sau này muốn Orca **tự tạo** sandbox thay vì dùng pool có sẵn: Orca hỗ trợ *per-workspace environment* — mỗi worktree boot môi trường riêng từ recipe commit trong repo (`orca.yaml` + lifecycle scripts), create spin up / suspend / resume / destroy tear down. Local Docker và plain SSH host đều là provider hợp lệ.

Cách bật: Settings → Experimental → **Cloud VM** → cài skill `orca-per-workspace-env` → bảo agent *"Use the orca-per-workspace-env skill to set up a per-workspace environment for this repo"*.

Script vòng đời đại khái:

```bash
# create.sh
NAME="orca-${WORKSPACE_ID}"
sbx create shell "$REPO_PATH" --name "$NAME" --cpus 4 -m 8g \
    -t myorg/django-agent:latest -q
echo "host=${NAME}.sbx user=agent"   # Orca dial vào đây

# suspend.sh → sbx stop "$NAME"
# resume.sh  → sbx exec "$NAME" true
# destroy.sh → sbx rm -f "$NAME"
```

Lưu ý: entry `environmentRecipes` phải nằm trên **primary checkout** của `orca.yaml`, không chỉ trên feature branch, thì recipe mới hiện lúc create worktree.

---

## Nguồn tham khảo

- Docker Sandboxes CLI: <https://docs.docker.com/reference/cli/sbx/>
- `sbx create` (flags `--cpus`, `--memory`, `--template`): <https://docs.docker.com/reference/cli/sbx/create/>
- Ways to run Orca (SSH targets, Remote Orca Servers, Cloud VM): <https://www.onorca.dev/docs/ways-to-run>
- SSH worktrees: <https://www.onorca.dev/docs/ssh>

