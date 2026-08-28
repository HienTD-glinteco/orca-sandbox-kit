# Checklist — thử kiến trúc "orca serve trong sandbox, phone pair thẳng vào"

Mục tiêu của bài test: xem session **local** bên trong một Orca chạy trong sandbox
có hiện chữ trên điện thoại không. Nếu có, ta đi vòng qua được con bug
session-SSH-treo-spinner thay vì phải sửa nó.

Chạy trên `master` (kit cũ). Refactor host-pool nằm ở nhánh `host-pool`, không đụng tới.

---

## 0. Trước khi chạm vào sandbox

- [ ] **Nâng app điện thoại lên `mobile-android-v0.0.46`** (bản bạn đang chạy là 0.0.44).
      Miễn phí, và tránh cảnh debug một lỗi đã được sửa.
- [ ] Đẩy API key vào sandbox nếu chưa từng làm — trên **host**:
      `sbx secret set anthropic --sandbox <tên> -t "$ANTHROPIC_API_KEY"`.
      Thiếu nó thì agent trong worktree vẫn khởi động rồi đứng ở màn hình đăng nhập
      của chính nó — trông giống hệt lỗi ta đang săn.

## 1. Dựng sandbox và nối cả hai client

**`make up` luôn chạy trước.** Nó làm hai việc: giữ sandbox khỏi bị `sbx` thu hồi,
**và** đảm bảo runtime đang chạy bên trong. Hai việc đó khác nhau — đánh thức box
không có nghĩa là Orca sống lại.

`sbx` thu hồi sandbox khi không có phiên agent nào bám vào; phiên SSH đang mở
**không** giữ được nó. Chỉ box tạo bằng `--kit ./kit/` mới tự dựng lại runtime
(kit có startup command chạy mỗi lần container sinh ra). Box nhận nuôi bằng
`make setup` thì không, nên sau `sbx stop` nó quay lại với **cổng vẫn publish đầy
đủ mà chẳng có gì nghe phía sau** — trong khi `sbx ls` vẫn báo "running" vì nó
đang nói về container mới. Runtime rơi riêng thì `make serve` là đủ.

Sandbox mới tinh, chưa có Orca:

- [ ] `make up SANDBOX=<tên>`
- [ ] `make setup SANDBOX=<tên>` — policy, curl/jq, cài Orca, đồng bộ helper,
      dựng runtime, rồi phát luôn cả hai link.

Sandbox đã cài Orca rồi, chỉ cần nối lại:

- [ ] `make up SANDBOX=<tên>`
- [ ] `make pair-all SANDBOX=<tên>`

Trong lúc `pair-all` chạy:

- [ ] **Desktop** — dán code vào Settings → Advanced → add a Server, rồi mở
      **Advanced trong chính form đó** và tick *"I am using an SSH tunnel to this
      local address"*. Không tick thì Orca từ chối link loopback **trước khi thử
      kết nối**, và báo `host-unreachable` nghe như lỗi mạng.
- [ ] **Điện thoại** — quét QR. **QR là credential** (device token + khoá E2EE):
      chỉ quét, không chụp gửi đi, không dán vào chat, không commit.
- [ ] Cả hai hiện **Connected**.

Đừng tự ghép `make ports` + `make address` + `make pair-mobile` cho máy cùng host.
Hai client cần hai endpoint khác nhau (desktop loopback, điện thoại tailnet) và
cổng phải khác 6768 — `pair-all` lo cả ba, làm tay là vấp đúng ba lần đã vấp.

## 2. Phép thử quyết định — XONG, kiến trúc này thắng

**Kết quả (2026-08-28): chat pane hiện chữ.** Điện thoại pair thẳng vào runtime
trong sandbox, session là local với runtime đó, và pane hiển thị bình thường.

Nói cho đúng: bug **không được sửa, mà được đi vòng qua**. Cấu hình hỏng là
*điện thoại pair với Orca desktop, session chạy trên execution host qua SSH* —
cấu hình đó vẫn hỏng y nguyên. Cái ta đổi là bỏ hẳn nó đi.

## 3. Việc còn lại của kiến trúc mới

- [ ] Đặt `ORCA_PROFILE_DIR` trỏ vào thư mục mount từ host, rồi tạo lại sandbox.
      Hiện profile nằm trong sandbox và mất theo `sbx rm` — chấp nhận được lúc
      thử, sai khi dùng thật.
- [ ] Tạo box mới bằng `make run` (có `--kit`) thay vì nhận nuôi box cũ: chỉ box
      có kit mới tự dựng lại runtime sau mỗi lần container sinh ra.
- [ ] Mỗi box một cổng host riêng — `pair-all` tự lo, đừng ghim tay.
- [ ] Cân nhắc `orcad` (PR 15968): runtime trên Node thuần, 4.43 MB, không
      Electron. Bỏ được ~205 MiB RAM + ~200 MB đĩa mỗi box. Phải build từ source,
      không có trong release asset.
- [ ] Quyết định số phận nhánh `host-pool`: bỏ hẳn, hay giữ làm lựa chọn thứ hai.

## 4. Báo cáo upstream — tuỳ bạn, không còn chặn đường nào

Bug vẫn tồn tại cho cấu hình điện thoại→desktop→SSH. Muốn gửi thì cần một dòng
log để chốt phía nào lỗi:

- [ ] Thoát Orca desktop, chạy lại với stdout đổ vào file:
      `nohup "$(ls ~/Applications/orca-linux_*.AppImage | head -1)" > /tmp/orca-stdout.log 2>&1 &`
- [ ] Trên điện thoại: mở session SSH bị treo, để yên ~15 giây.
- [ ] `grep 'mobile-terminal-stream' /tmp/orca-stdout.log`

| Thấy | Nghĩa là |
| --- | --- |
| `bytes: 0`, hoặc không có dòng nào | Desktop gửi snapshot rỗng → lỗi backend, đúng hàm `terminal-legacy-subscribe-snapshot.ts`, nhánh chờ renderer mount 3 giây |
| `bytes` > 0 | Desktop gửi đủ chữ → lỗi phía mobile (`TerminalWebView` / định tuyến handle) |

- [ ] `BUG-mobile-sandbox-session-hangs.md` (ở nhánh `host-pool`) đã soạn sẵn,
      thêm kết quả trên rồi gửi.

## 5. Tồn đọng — không phụ thuộc kết quả test

- [ ] `UPSTREAM-BUG-sbx-ssh-multiplex.md`: điền `sbx version` vào chỗ `<fill in>` rồi gửi.
      Báo cáo đã đầy đủ repro tối thiểu, không cần Orca.
- [ ] Quyết định: nhánh `host-pool` merge vào `master`, hay để riêng.
      Hiện `master` là kiến trúc "Orca trong sandbox", `host-pool` là "Orca trên host + pool SSH".
      Hai cái mâu thuẫn nhau, sớm muộn phải chọn một.
- [ ] Nếu giữ cả hai: viết một dòng ở đầu README nói rõ nhánh nào là đường chính.
