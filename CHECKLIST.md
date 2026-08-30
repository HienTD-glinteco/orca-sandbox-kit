# Việc còn lại — kiến trúc "Orca serve trong sandbox, client pair thẳng vào"

Bài test đã xong, không cần chạy lại.

**Kết quả (2026-08-28): chat pane hiện chữ.** Điện thoại pair thẳng vào runtime
chạy trong sandbox, session là *local* với runtime đó, và pane hiển thị bình
thường. Nói cho đúng: bug **không được sửa, mà được đi vòng qua**. Cấu hình hỏng
là *điện thoại pair với Orca desktop, session chạy trên execution host qua SSH* —
cấu hình đó vẫn hỏng y nguyên. Cái ta đổi là bỏ hẳn nó đi.

Quy trình dựng box và pair hai client đã chuyển hết sang [GUIDE.md](GUIDE.md):
§2 hai đường vào (nhận nuôi box có sẵn vs tạo box bằng `--kit`), §5a hai client
trên cùng một sandbox, kể cả ô tick "SSH tunnel" mà desktop bắt buộc phải bật.
File này chỉ còn những việc chưa làm.

---

## 1. Kiến trúc

- [ ] Đặt `ORCA_PROFILE_DIR` trỏ vào thư mục mount từ host, rồi tạo lại sandbox.
      Hiện profile nằm trong sandbox và mất theo `sbx rm` — chấp nhận được lúc
      thử, sai khi dùng thật. Cách làm: [GUIDE §8a](GUIDE.md).
- [ ] Chuyển sang box tạo bằng `make run` (có `--kit`) thay vì nhận nuôi box cũ.
      Khác biệt duy nhất nhưng dai dẳng: chỉ box có kit mới tự dựng lại runtime
      mỗi lần container sinh ra. Box nhận nuôi thì lần nào cũng phải `make up`.
- [ ] Cân nhắc `orcad` (PR 15968): runtime trên Node thuần, 4.43 MB, không
      Electron. Bỏ được ~205 MiB RAM + ~200 MB đĩa mỗi box. Phải build từ source,
      không có trong release asset.
- [ ] Quyết định số phận nhánh `host-pool`: bỏ hẳn, hay giữ làm lựa chọn thứ hai.
      `master` là "Orca trong sandbox", `host-pool` là "Orca trên host + pool
      SSH" — hai cái mâu thuẫn nhau, sớm muộn phải chọn một. Nếu giữ cả hai thì
      viết một dòng ở đầu README nói rõ nhánh nào là đường chính.

## 2. Báo cáo upstream — tuỳ bạn, không còn chặn đường nào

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
- [ ] `UPSTREAM-BUG-sbx-ssh-multiplex.md` (cũng ở `host-pool`): điền `sbx version`
      vào chỗ `<fill in>` rồi gửi. Repro đã tối thiểu, không cần Orca.
