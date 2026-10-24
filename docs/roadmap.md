# Lộ trình OSMates

- Ngày: 2026-10-22, tại commit `70c6ec5`.
- Nguồn: code, ADR đến 0070, phản hồi người dùng và thay đổi của nền tảng đọc ngày 2026-10-22.
- Ước lượng tính cho một người làm toàn thời gian cùng coding agent. Đây là ước lượng thô.

## 0. Cách đọc

- Mỗi task có mã ổn định theo mảng:

  | Mã | Mảng |
  |---|---|
  | `AG` | MCP và agent |
  | `SF` | an toàn cho agent |
  | `WE` | engine Hypervisor.framework |
  | `WG` | tích hợp Windows guest |
  | `MG` | macOS guest |
  | `LX` | Linux guest |
  | `ST` | lưu trữ |
  | `NW` | mạng |
  | `UI` | app |
  | `DV` | workflow dev và CI |
  | `GP` | GPU |
  | `RL` | phát hành |
  | `QA` | chất lượng |
  | `HZ` | chân trời |
  | `FX` | lỗi và nợ kỹ thuật |

- Ưu tiên: P0 chặn mốc, P1 cần cho mốc, P2 nên có, P3 để sau.
- Cỡ: S tối đa 2 ngày, M tối đa 1 tuần, L tối đa 3 tuần, XL hơn 3 tuần.
- "Xong khi" là tiêu chí nghiệm thu. Task nào cũng kèm test tự động, như mọi spike trước đây.
- Mỗi task lớn có ADR riêng trước khi code.

## 1. Trạng thái ngày 2026-10-08

| Mảng | Đã có | Chưa có |
|---|---|---|
| Kiến trúc | App, `osmatesd`, một worker mỗi VM, CLI, MCP stdio hai thế hệ; XPC có xác thực; daemon khởi động lại không mất VM; job trong daemon; agent protocol 2 | API ổn định có tài liệu |
| Linux (VZ) | Debian 13, Ubuntu 26.04, Fedora 44 từ cloud image có kiểm chữ ký; cloud-init; agent vsock; snapshot đĩa và RAM | Image tùy ý, cài từ ISO, desktop image, Rosetta, share, clipboard, port forward, GPU, Secure Boot |
| macOS (VZ) | Cài từ IPSW, provisioning lần boot đầu, agent qua `.pkg`, snapshot | Danh mục phiên bản, cài agent tự động, clipboard, kéo thả, resize đĩa, USB |
| Windows (engine riêng) | Bàn phím và tablet USB, NVMe, DVD, mạng virtio-net, cổng serial cho agent, TPM 2.0, Secure Boot 2011 và 2023, ACPI, SMBIOS, nút nguồn, snapshot đĩa, virtio GPU 2D đổi kích thước theo cửa sổ và `vm resize`, scale 200%, clipboard hai chiều với Mac (text, ảnh, file), share thư mục Mac qua virtio-fs, con trỏ của người dùng trong cửa sổ, kéo file giữa Mac và guest hai chiều, bàn phím trong cửa sổ (chờ chạy UI test và bước tay) | Snapshot RAM và suspend, âm thanh, USB passthrough, hiệu năng đĩa, 3D |
| MCP | 32 tool: lifecycle, clone, chạy dùng-một-lần, exec nền và stream, file và thư mục, snapshot, screenshot có frame, chờ màn hình, OCR, input theo từ vựng của Anthropic, OpenAI và Gemini, gõ và dán text, đọc và ghi clipboard của guest, a11y tree và thao tác theo ref trên Windows, đăng nhập, sự kiện, log, job; resource, profile; đăng ký 13 client; plugin Claude Code | A11y tree trên Linux và macOS, port forward, lease, duyệt, egress, audit |
| App GUI | Cửa sổ thư viện (tìm kiếm, ảnh thu nhỏ, start, shut down, xóa), trình tạo máy Linux, macOS và Windows có tiến độ và hủy, Settings; cửa sổ VM với bắt bàn phím, menu, toolbar, full screen, Send Keys, pause, snapshot và resize trên cả hai engine (chờ chạy UI test và bước tay) | Danh sách snapshot, cài đặt theo máy, mục Agents, onboarding, menu bar extra, thông báo |
| Phát hành | Không có | Notarize, Sparkle, license, website, tài liệu, trang terms, refund, privacy |

Đã kiểm chứng hôm nay, trước M1:

- Integration `HypervisorEngine`: 6/6 pass.
- Integration `Windows`: pass trong 595 giây, gồm cài, desktop 1920x1200, agent, copy file, nút nguồn và snapshot.
- CI xanh.

Đã kiểm chứng hôm nay, sau M1 (ADR 0031 đến 0036):

- `make test`: 445 test Swift và 41 test của agent pass.
- `make integration`: 38 test trong 14 suite pass, còn 3 known issue cũ của nền tảng.
- `make contract`: Claude Code và Codex pass.
- Integration `Windows` với Windows 11 build 26300: pass trong 980 giây, gồm mọi kiểm tra M1: màn hình đăng nhập, đăng nhập có kiểm chứng, dán, frame mới sau click, 1 GiB qua chương trình, copy từ 40 MB/s, snapshot có flush và revert.
  - Lần chạy trước đó với build 26300 lộ lỗi đăng nhập lúc vừa khởi động; đã sửa (ADR-0037).
- macOS: kiểm tay trên máy dev: 1 GiB qua `cat`, copy 400 MB/s, dán, đăng nhập ở màn hình khóa với `--locked`, snapshot có flush. Suite cài macOS chưa chạy vì không có IPSW trong cache.

## 2. Nguyên tắc chọn thứ tự

1. Sửa cái đang sai với agent trước khi thêm tính năng (`AG-01`, `AG-02`).
2. Chiều sâu cho agent là lợi thế chính:
   - Job bất đồng bộ, clone theo phiên, kết quả có kiểm chứng, a11y tree.
   - An toàn mặc định: không share, không clipboard, không trả secret, duyệt ở host, guest không với tới loopback của Mac (`SF-12`).
   - Agent và người dùng chung một máy: quyền theo client (`SF-01`) và lease (`SF-03`), rồi giành quyền và con trỏ của agent (`UI-13`), trước `SF-05` và `SF-06`.
3. Windows phải dùng được hằng ngày trước khi làm GPU: clipboard, file, đổi độ phân giải, suspend, hiệu năng.
4. Ấn tượng đầu phải sạch:
   - Cài Windows không treo và không cần bấm phím (`FX-10`, `WE-13`).
   - Mạng lúc start chắc (`NW-03`).
   - Bản cập nhật không làm hỏng máy có sẵn (`RL-16`).
5. App GUI là điều kiện để có người dùng ngoài dev CLI.
6. Phát hành sạch từ bản đầu:
   - Notarize, license minh bạch, notice mã nguồn mở, tracker công khai, known issues và nhãn beta (`RL-12`).
   - Phản hồi nhanh trong tuần đầu.
7. Giữ ADR-0002: chỉ API public và chuẩn mở; không đăng ký hay xin thêm gì ngoài tài khoản Apple Developer và MoR (mục 6).

## 3. Các mốc

| Mốc | Mục tiêu | Xong khi | Ước lượng |
|---|---|---|---|
| M1 | Lõi agent v2 | Agent ở mọi client không bị timeout, thấy ảnh, có job nền, clone, gõ text, kết quả kiểm chứng | 3 đến 5 tuần |
| M2 | Windows dùng hằng ngày | Cài không cần bấm phím, clipboard, file, đổi độ phân giải, suspend và snapshot RAM, âm thanh, đĩa và mạng nhanh, mạng lúc start chắc, phím tắt kiểu Mac, a11y tree, SMBIOS và CPU ổn định, đếm đúng RAM của máy | 9 đến 11 tuần |
| M3 | App GUI MVP | Người không dùng CLI tạo, chạy, dùng và snapshot được VM | 5 đến 7 tuần (song song M2 nếu có người) |
| M4 | An toàn cho agent | Opt-in, scope, duyệt, lease, giành lại máy từ agent, guest không với tới loopback của Mac, egress allowlist, proxy credential, audit, ghi lại phiên, preset "agent sandbox" | 9 đến 11 tuần |
| M5 | Workflow dev và CI | Port forward, sync workspace, `run` dùng-một-lần, chạy không người trông, runner CI, template, provider benchmark | 4 đến 6 tuần |
| M6 | Linux và macOS sâu hơn | Image tùy ý và ISO, desktop image, clipboard, USB, cài agent tự động cho macOS, a11y tree, ngôn ngữ và layout lúc tạo, dung lượng rõ, import | 8 đến 11 tuần; MG-01 và MG-04 làm trước beta |
| M7 | Beta riêng | Ký, notarize, Sparkle, license, website và docs, chẩn đoán, known issues, cập nhật không làm hỏng máy có sẵn, repo public ngay trước DMG đầu | 3 tuần |
| M8 | 1.0 | Soak, hiệu năng, a11y của app, bản địa hóa, hỗ trợ, đã sửa lỗi beta | 4 đến 6 tuần |
| M9 | GPU | 3D cho Linux trên VZ; D3D12 cho Windows qua driver có chữ ký Microsoft từ upstream | 12 tuần trở lên |
| H | Chân trời | Mục 5 | liên tục |

Đường găng tới beta: M1, M2, M3, M4, mọi lỗi P0 còn mở trong mục "Lỗi và nợ kỹ thuật đang biết", DV-06, LX-10, DV-11, MG-01, MG-04, M7.

- M2 và M4 tính tới tiêu chí "Xong khi" của mốc, không chỉ phần P0: RL-14 chờ M2, M3, M4 xong, và DMG đầu chờ RL-14.
- Trong M4: SF-01 và SF-03 trước, rồi UI-13, rồi SF-05 và SF-06.
- Khoảng 6 tháng cho một người tính từ 2026-10-08, tức beta riêng khoảng 2027-04 (ước lượng).
- Ngày 2026-10-13 đường găng thêm khoảng 6 đến 15 tuần theo cỡ task.
- Trong đó việc mới và việc lên P0, tính cả FX-21, khoảng 4 đến 10 tuần; WE-07, WE-21, SF-07 và SF-08, do RL-14 kéo vào, khoảng 2 đến 5 tuần.
- Chủ dự án giữ nguyên mốc beta.
- Ngày 2026-10-22 đường găng thêm khoảng 2,5 đến 8 tuần theo cỡ task:
  - MG-01 (M): tới 1 tuần.
  - MG-04 (L), gồm helper app mà MG-03 dùng lại: tới 3 tuần.
  - SF-09 lên P0 và WE-22 mới (S): mỗi việc tới 2 ngày.
  - UI-13 từ M lên L theo thiết kế, 8 ngày: thêm 3 ngày.
  - SF-01 từ M lên L theo thiết kế: thêm tới 2 tuần.
  - FX-20 từ S lên M: thêm tới 3 ngày; về lại S nếu đĩa gắn `cached` giữ được bộ nhớ, vì không cần nhánh kernel 16 KiB.
- WG-13 nằm ngoài đường găng, nhưng một người làm nên vẫn tốn tới 2 ngày.

## 4. Danh sách task

### M1. Lõi agent v2

- [x] **AG-01** (P0, S) Kiểm tra Codex có nhận ảnh từ `screen_capture` không (openai/codex#10334).
  - Nếu không: đưa metadata vào text, và chỉ trả `structuredContent` cho client nhận được nó.
  - Xong khi: contract test với Codex thấy ảnh.
  - Kết quả: kết quả có ảnh không còn `structuredContent`, metadata nằm trong text. Contract test với Codex và Claude Code đọc đúng màu và vị trí hình vuông.
- [x] **AG-02** (P0, L) Thao tác dài trả handle ngay:
  - Áp dụng cho `vm_create`, `vm_exec` chạy lâu, snapshot có RAM, `vm_start --wait`.
  - Thêm tool `job_status`, `job_output` (đọc theo offset) và `job_cancel`.
  - `notifications/progress` chỉ gửi khi request có `progressToken`.
  - Dùng extension Tasks khi client khai báo.
  - Xong khi: không call nào giữ quá 30 giây theo mặc định.
  - Kết quả: job trong `osmatesd` (ADR-0031); call chờ tối đa 30 giây; hủy job thì giết chương trình.
- [x] **AG-03** (P0, L) Exec trong guest:
  - Process chạy nền sống tiếp sau khi call kết thúc.
  - stdout/stderr dạng stream có backpressure, stdin, signal, framing exit status.
  - Không mất output, không dồn stdin vào RAM, không quay CPU sau EOF.
  - Xong khi: test với 1 GiB stdin/stdout nhị phân trên cả ba OS.
  - Kết quả: 1 GiB qua `cat` mất 12 giây trên Debian và macOS, 21 giây qua PowerShell trên Windows, hash khớp (ADR-0032).
- [x] **AG-04** (P0, M) `vm_clone` và `osmates vm clone`:
  - Nguồn là máy hoặc snapshot; tùy chọn `ephemeral` (xóa khi stop) và `owner`.
  - Bản clone có MAC, machine identifier, SMBIOS UUID và tên mới; từ chối trùng tên.
  - Kết quả: clone máy đang chạy dưới 1 giây (ADR-0033). Bản clone có SMBIOS UUID mới ở cả hai engine (ADR-0039); `/etc/machine-id` của systemd giữ nguyên.
- [x] **AG-05** (P0, M) `osmates run` và tool tương ứng: clone dùng-một-lần, copy vào, exec, copy ra, xóa kể cả khi lỗi, trả exit code.
- [x] **AG-06** (P0, M) Gõ text:
  - Tool gõ text riêng, thêm chế độ dán qua clipboard của agent cho layout không phải US.
  - Tên phím đồng nghĩa: `CTRL`, `ENTER`, `Return`, `super`, `cmd`, `meta`.
  - Kết quả: dán chạy trên Windows và macOS; Linux chưa có clipboard, chờ `LX-04`.
- [x] **AG-07** (P0, M) Input xong thì chụp frame mới:
  - Trả `frame_id`, dựa trên bộ đếm frame của ramfb, virtio GPU và SCK.
  - Thêm `screen_wait` với `until: changed | stable`.
  - Xong khi: Windows trả frame mới trong dưới 200 ms sau click.
  - Kết quả: ramfb và SCK so sánh từng byte, virtio GPU đếm present (ADR-0035).
- [x] **AG-08** (P1, M) Bộ từ vựng input khớp `computer_toolset_20260801`, OpenAI `computer` và Gemini:
  - Nút chuột down/up, giữ modifier khi click hoặc cuộn, triple click, `hold_key`, `cursor_position`.
  - `wait` tới 300 giây, cuộn theo pixel, `zoom` một vùng ở độ phân giải gốc.
  - Kết quả: VZ chỉ có ba nút chuột, `back` và `forward` bị từ chối trên Linux và macOS; engine có đủ năm nút.
- [x] **AG-09** (P1, M) `screen_text`: OCR bằng Vision ở host, trả text kèm khung, theo tọa độ screenshot.
  - Kết quả: lần gọi đầu của mỗi bản build mất vài phút vì hệ thống chuẩn bị model của Vision.
- [x] **AG-10** (P1, S) Phiên MCP không đứt khi VM restart hay revert:
  - Không giữ trạng thái theo kết nối; handle do server tạo.
  - Mọi id mà lệnh sau cần đều có trong text, cho client chỉ đọc text.
- [x] **AG-11** (P1, S) Lint schema tool trong CI:
  - Root `type: object`, không combinator ở gốc, không mảng type.
  - Dùng luật của Claude, Bedrock, Gemini và OpenAI.
- [x] **AG-12** (P1, M) Kết quả có kiểm chứng:
  - Input và exec trả `verified | unverified | failed` kèm bằng chứng: màn hình đổi, agent xác nhận.
- [x] **AG-13** (P1, L) File lớn:
  - Push và pull dạng stream nhiều chunk, cả thư mục (tar), có tiến độ.
  - Windows copy vào từ 4 MB/s lên ít nhất 40 MB/s: TRB lớn hơn và hàng đợi bulk sâu hơn trên cổng serial USB.
  - Kết quả: Windows copy vào khoảng 90 MB/s, copy ra 93 MB/s với 1 GiB trên máy đã ổn định; ngay sau khi cài, lúc Windows còn bận, khoảng một nửa (ADR-0032).
  - Nguyên nhân chính không phải cỡ TRB: xHCI thiếu Transfer Event khi Stop Endpoint nên Windows chờ 2 giây mỗi lần hủy đọc, base64 trong JSON, và SHA-256 chạy bằng phần mềm trong agent Windows.
  - Windows đọc cổng serial 4 KiB mỗi lần; muốn nhanh hơn nữa phải đổi kênh.
- [x] **AG-14** (P1, M) `vm_info` và `vm_logs`: địa chỉ, OS, trạng thái agent, kích thước màn hình, snapshot; serial log, log worker.
- [x] **AG-15** (P1, M) Sự kiện từ guest:
  - Màn hình đăng nhập, hộp thoại UAC/TCC, agent mất heartbeat, guest treo.
  - Đưa ra qua `subscriptions/listen` (2026-07-28) hoặc tool `vm_events` cho client cũ.
  - Kết quả: UAC của Windows và hộp thoại xin mật khẩu admin của macOS thành sự kiện.
  - Hộp thoại TCC của macOS không nhận ra được từ ngoài: process hiện nó không thoát sau khi đóng.
- [x] **AG-16** (P1, M) Đăng ký một chạm:
  - `osmates mcp install <client>` cho Claude Code, Claude Desktop, Codex, Antigravity/Gemini CLI, Grok, Cursor, VS Code, Windsurf, Cline, Zed, OpenCode, Xcode 27.
  - Hiện diff, có backup, có gỡ.
  - Kết quả: 13 client; Windsurf nay là Devin.
- [x] **AG-17** (P1, S) Đăng nhập Windows và macOS:
  - Tool `vm_sign_in` gõ mật khẩu lấy từ Keychain ở màn hình đăng nhập.
  - Mật khẩu không bao giờ nằm trong kết quả MCP.
  - Kết quả: Windows kiểm chứng qua agent. macOS không có API public cho biết màn hình có khóa không, nên ở màn hình khóa phải truyền `locked` và kết quả là `unverified` (ADR-0034).
  - Đăng nhập chờ màn hình đứng yên trước mỗi phím: ngay sau khi Windows khởi động, mật khẩu gõ trong lúc màn chắn còn kéo lên thì mất (ADR-0037).
- [ ] **AG-18** (P2, M) Contract test hằng đêm với từng client: Claude Code, Codex, Antigravity, VS Code, Cursor, agent trong Xcode 27.
  - Đã có: `IntegrationTests.ClientContract` cho Claude Code, Codex, Gemini CLI và Cursor; `make contract`; workflow hằng đêm chạy khi biến `CONTRACT_RUNNER` chỉ tới một runner tự host.
  - Đã chạy pass: Claude Code, Codex.
  - Chưa chạy được: Gemini CLI (tài khoản trên máy dev bị từ chối, Google yêu cầu chuyển sang Antigravity), Cursor (chưa cài CLI).
  - Còn thiếu: runner tự host; Antigravity, VS Code và Xcode không có chế độ headless nên chưa có test.
- [x] **AG-19** (P2, S) Resource `osmates://{vm}/info`, `/screen` và guide; một Claude Code plugin gồm MCP và skill.
  - Kết quả: thêm resource `osmates://{vm}/events`; plugin ở `plugins/osmates`, qua `claude plugin validate --strict`.
- [x] **AG-20** (P1, S) Profile tool khi đăng ký client: `read-only`, `operator`, `full`.
  - `read-only`: list, info, screenshot, đọc file, danh sách snapshot, log.
  - `osmates mcp --profile read-only` chỉ liệt kê và chỉ nhận tool chỉ đọc.
  - Daemon ép profile theo danh tính client khi có `SF-01`; trước đó profile chỉ là lớp lọc phía client.
- [ ] **AG-21** (P1, S) Input nêu screenshot nó dựa vào: `frame_id` cho `input_actions`, `--frame` cho CLI; từ chối khi màn hình đã đổi kích thước từ frame đó, kể cả sau restart (ADR-0044). Làm sau `WE-02`.
- [ ] **AG-22** (P2, S) `osmates mcp install hermes` cho Hermes Agent (cấu hình `mcp_servers`): hiện diff, có backup, có gỡ như AG-16.
  - Xong khi: test của AG-16 cho cài, diff, backup và gỡ pass với file cấu hình `mcp_servers` của Hermes; contract test của AG-18 chạy với Hermes ở chế độ không tương tác, hoặc ghi lý do nếu nó không có chế độ đó.
- [ ] **AG-23** (P2, S) Ngân sách kích thước `tools/list` trong CI, cạnh lint của AG-11: trần cho tổng byte và cho mỗi tool, cho client nạp mọi tool lúc đầu (Codex, Gemini CLI, VS Code).
  - Claude Code chỉ nạp tên tool và server instructions lúc đầu (trần 4.096 ký tự); mô tả tool nạp khi tìm (trần 16.384).
  - Server instructions mở đầu bằng một câu nói server làm gì và khi nào dùng.
  - Giữ mỗi thao tác một tool để profile (AG-20) và scope (SF-01) lọc theo tên.
  - Xong khi: CI in tổng hiện tại và fail khi một PR vượt trần, khi server instructions quá 4.096 ký tự hay khi một mô tả tool quá 16.384.

### M2. Windows dùng hằng ngày

Engine:

- [x] **WE-01** (P0, M) Bảng SMBIOS qua fw_cfg (`etc/smbios/smbios-tables`):
  - Type 0, 1, 2, 3, 4, 17; UUID và serial cố định theo máy, giữ khi di chuyển, đổi khi clone.
  - Xong khi: `Win32_ComputerSystemProduct` có UUID của máy và `Win32_BIOS` có serial của máy, cả hai giữ nguyên qua stop và start, snapshot và revert, di chuyển bundle, và khác ở bản clone.
  - Kết quả: engine cho type 1, 2, 3, 4, 16, 17, 19, 32; type 0 là của EDK2. UUID là identifier của máy, serial suy từ nó (ADR-0039). Integration `Windows` với build 26300 giữ cả hai qua restart và revert; build 26100 giữ cả hai qua stop và start, revert và di chuyển bundle; bản clone có cái riêng ở cả hai.
- [ ] **WE-02** (P0, M) Đổi độ phân giải:
  - Sự kiện đổi cấu hình của virtio GPU kèm EDID mới khi cửa sổ đổi cỡ hoặc qua `vm resize`; có debounce.
  - Scale Retina đặt qua agent (DPI).
  - Xong khi: kéo cửa sổ thì Windows đổi mode trong 1 giây, con trỏ đúng chỗ.
  - Đã làm ([ADR-0044](adr/0044-display-follows-the-window.md)): virtio GPU có BAR 0 64 MiB, kích thước ưa thích đổi được bằng `VIRTIO_GPU_EVENT_DISPLAY` qua MSI-X, chỉ coi là driver nhận khi `GET_DISPLAY_INFO` đã trả kích thước mới, hàng đợi chạy ngoài luồng vCPU; EDID cho mọi kích thước của luật (rộng 640 đến 4088 theo bước 8, cao 480 đến 4095, Windows ít nhất 1024x720 điểm); agent `display/set` qua session helper đặt mode bằng `SetDisplayConfig` và scale bằng `Win8DpiScaling`/`LogPixels`; cửa sổ engine đổi cỡ theo `DisplayWindowSizing`; `vm resize`, `vm_resize`, `vm create --scale`; Windows mới mặc định 2880x1800 scale 2.
  - Đã kiểm trên windev (Windows 11 24H2) với build cuối: 20 lần `vm resize` từ 1024x720 đến 4088x4095 (30 Hz), scale 1 và 2, hiện kích thước đã vẽ trong 118 đến 231 ms tính từ CLI (trung vị 170), ảnh chụp ngay sau đó không còn đen; driver xác nhận trong 5 đến 6 ms, `display/set` 51 đến 120 ms (trung vị 69); `display/set` chờ tới lúc đăng nhập, mở khóa hay đóng UAC mất 41 đến 631 ms (trung vị 159); sau khi đăng nhập Windows từ chối đổi mode (`ERROR_ACCESS_DENIED`) tới khi màn hình chào nhường chỗ cho desktop, có lần gần 4 giây. Con trỏ của Windows và `cursor_position` trùng nhau sau khi đổi; màn hình khóa đổi ngay, UAC thì chờ; đăng xuất rồi resize rồi `vm sign-in` đạt 5/5 lần; scale đặt ở màn hình đăng nhập có hiệu lực từ lần đăng nhập thứ hai; màn hình đã tắt theo power plan vẫn đổi; kích thước chọn trong Windows được ghi lại, 800x600 thì không; máy 3840x2400 mở vừa màn hình ở 1648x1030; giữ kích thước qua restart sau khi đăng nhập; kích thước màn hình đăng nhập lấy từ cơ sở dữ liệu hiển thị của Windows không được ghi lại, kể cả khi nó hiện sau khi agent trả lời. `IntegrationTests.Windows` từ ISO đạt.
  - Còn lại: 20 lần kéo góc cửa sổ và vào ra full screen bằng tay trên windev, ghi trung vị và tối đa vào ADR-0044 (công cụ của agent không kéo được cửa sổ).
- [ ] **WE-03** (P0, XL) Snapshot RAM và suspend cho engine:
  - Lưu thanh ghi vCPU, trạng thái GIC (`hv_gic_state_*`), timer và trạng thái từng thiết bị: xHCI, NVMe, virtio GPU, TPM, USB.
  - RAM ghi ra file rồi `clonefile`.
  - Suspend khi thoát app.
  - VM Generation ID của ACPI đổi khi revert snapshot: đó là cách Windows biết máy được khôi phục.
  - Xong khi: snapshot có RAM và revert máy 8 GiB trong dưới 10 giây, chạy 50 lần liên tiếp không lỗi.
  - Phần 1 đã làm ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)): lưu và khôi phục vCPU (mọi thanh ghi hệ thống EL0 và EL1 Hypervisor.framework đọc ghi được, SIMD, SME, ICC, SError; thanh ghi ID ghi lại vào mọi vCPU trước GIC và so từng trường theo độ rộng và dấu của Arm), GIC theo cả hai đường (dữ liệu `hv_gic_state`, hoặc thanh ghi khi framework từ chối), một offset counter chung cho mọi vCPU với phép trừ quấn; `MachineState` là binary plist, `MemoryImage` ghi bằng 4 luồng, stripe 64 MiB, `F_NOCACHE`, bỏ trang 16 KiB toàn 0 (trang guest chưa chạm thì không đọc) rồi đục lỗ; công cụ `OSMatesStateProbe` và `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC`. Chưa gọi trong sản phẩm: thiết bị, snapshot có RAM, revert, Generation ID và suspend là phần 2 đến 4. Probe ngày 0 (M4 Pro, macOS 27.0.1): 8 GiB ghi trong 3,9 giây với 4 luồng (1 luồng 16,3 giây, 8 luồng 4,5 giây), đọc lại 2,2 giây; 109/109 thanh ghi hệ thống đọc ghi được, mọi thanh ghi ID_AA64 nhận lại giá trị của nó, và mọi thanh ghi có trường lớn hơn 0 nhận cả giá trị thấp hơn; khôi phục ở process khác qua cả hai đường giữ đúng mọi thanh ghi, guest nhận SPI, SGI, timer ảo và timer vật lý, counter chạy tiếp lệch dưới 0,1 ms. Counter vật lý của guest đi theo counter ảo nên deadline của timer vật lý giữ nguyên, không cần tính lại. Windows 11 build 26300 có sẵn `wgencounter.inf` nhận `VM_Gen_Counter`, và không đặt timer vật lý. Chưa kiểm counter qua giấc ngủ của host.
- [x] **WE-04** (P0, L) Hiệu năng đĩa:
  - I/O bất đồng bộ ngoài luồng vCPU, NVMe nhiều hàng đợi, gộp interrupt.
  - Xong khi: fio đọc tuần tự ít nhất 1.5 GB/s và 4K QD32 ít nhất 60k IOPS trên bản Debug khi host rảnh. Đây là mức nền tảng cho phép: Hypervisor.framework chiếm 39 đến 46% thời gian vCPU, nên Windows không tới 100k như tiêu chí cũ ([ADR-0046](adr/0046-hypervisor-disk-io.md)).
  - Đã làm ([ADR-0046](adr/0046-hypervisor-disk-io.md)): doorbell chỉ xếp việc; lệnh I/O chạy trên 32 luồng mỗi đĩa, `preadv`/`pwritev` thẳng vào bộ nhớ guest (FX-19 đổi thành `pread`/`pwrite` qua buffer của luồng I/O, [ADR-0052](adr/0052-nvme-resets-without-waiting-for-the-host.md)); completion theo thứ tự xong, entry đến cùng lúc chung một interrupt, và queue I/O chờ driver ghi head doorbell rồi mới gửi interrupt kế; Flush, FUA và ghi khi tắt cache xong sau `F_FULLFSYNC`; kiểm PRP, queue, LBA của guest; snapshot chờ đĩa yên rồi sync; ổ host đầy thì máy `paused` (FX-09). `IntegrationTests.Windows` đo bằng fio 3.43: ghi file rồi đọc hết một lần trước, sau đó lấy lần tốt nhất trong ba lần đo, vì ảnh đĩa đi qua page cache của host (cache nguội bản Debug chỉ được 1.1 GB/s và 35k IOPS); kết quả vẫn phụ thuộc áp lực bộ nhớ của host.
  - Đo trên windev (Windows 11 24H2, QD32 là 4 job × 8): bản Debug đọc tuần tự 4.1 đến 4.5 GB/s (trước 1.6), 4K ngẫu nhiên 67k đến 86k IOPS (trước 68.5k); bản Release 4.9 đến 7.8 GB/s và 77k đến 86k. Host bận build của dự án khác (load average 60 đến 90) thì bản Debug chỉ đọc tuần tự 1.0 GB/s và 21k đến 31k IOPS, một lần chạy suite Windows đo được 14k đến 30k, vì luồng vCPU chạy ở QoS mặc định (WE-17); ngưỡng của suite cần host rảnh.
  - 100k vượt quá mức Windows đạt được trên engine với Hypervisor.framework ở Mac này: bốn vCPU bận 98% thời gian; theo `hv_vcpu_get_exec_time` guest chạy 44 đến 48% thời gian vCPU, Hypervisor.framework 39 đến 46% (world switch, trap GIC, PMU, IPI), exit của engine 5.5% (Release) và 14% (Debug, bản `make integration` đo). Exit là 1.67 lần mỗi I/O, đều là doorbell NVMe. StorNVMe không gửi Doorbell Buffer Config (7Ch): bảng lệnh của Microsoft ghi không hỗ trợ, và khi controller báo có (OACS bit 8), log admin command của windev qua một lần boot và một lần restart không có lệnh này, còn Ubuntu thì gửi cho từng đĩa; nên không bớt được exit doorbell của Windows. Giữ interrupt thêm khoảng 20 µs thì Release đạt 114k đến 116k, Debug 93k, nhưng StorNVMe đặt aggregation time 0 và engine không giữ interrupt guest không xin. DiskSpd arm64 chạy native cũng chỉ 51k đến 79k.
  - Quyết ngày 2026-10-12: tiêu chí là mức nền tảng đạt được, 4K QD32 ít nhất 60k trên bản Debug khi host rảnh, đúng ngưỡng `IntegrationTests.Windows` kiểm; không giữ interrupt mà guest không xin.
  - Kết quả ([ADR-0046](adr/0046-hypervisor-disk-io.md)): đạt tiêu chí trên main `3e10fea`. Lượt ISO trên commit này ngày 2026-10-22 qua 45/45 bước của `IntegrationTests.Windows` trên bản Debug, load host 7,7 lúc bắt đầu và 4,9 lúc kết thúc; bước `disk` đo fio đọc tuần tự 4,12 đến 4,17 GB/s và 4K ngẫu nhiên QD32 82.770 đến 83.585 IOPS. Cùng commit, `make integration` qua 74 test, có `HypervisorEngine.pausesWhileTheHostDiskIsFull` (FX-09).
- [x] **WE-05** (P0, L) Hiệu năng mạng:
  - Spike: kiểm `netkvm` ARM64 trong virtio-win có chữ ký Microsoft không.
  - Kết quả spike S8: có, Microsoft ký attestation (không phải WHQL), cùng lần nộp với `viogpudo` đang dùng. vmnet với checksum offload và TSO gộp TCP từ host thành frame tới 58 KiB ([báo cáo](spikes/2026-10-09-s8-virtio-win-arm64.md)).
  - Chủ dự án quyết: dùng `netkvm` ký attestation như `viogpudo`, bỏ adapter NCM, mỗi máy một card mạng.
  - Đã làm ([ADR-0042](adr/0042-virtio-net.md)): thiết bị virtio-net trên transport virtio có indirect descriptor, event index, hàng đợi điều khiển `CTRL_GUEST_OFFLOADS`, làm việc ngoài luồng vCPU và không ghi vào bộ nhớ guest sau reset; một interface vmnet mỗi lần chạy, bật checksum offload và TSO; frame TCP vmnet gộp đi nguyên khối tới driver có TSO, còn lại cắt theo MTU; `netkvm` lên đĩa answer file và cài ở lần đăng nhập đầu như `viogpudo`.
  - Xong khi: iperf3 host tới guest ít nhất 3 Gbps.
  - Kết quả: Windows 11 24H2 trên windev tải 4 GiB từ host ở 4 đến 23 Gbps tùy host bận build tới đâu (bản Debug), RSC của Windows nhận frame gộp, file ngẫu nhiên đi hai chiều khớp SHA-256; guest tới host 2.5 Gbps; khi Windows tắt RSC, thiết bị cắt từng frame và host tới guest còn 1.4 Gbps. Đo bằng `curl.exe` có sẵn trong Windows thay cho iperf3, `IntegrationTests.Windows` đòi ít nhất 3 Gbps.
- [ ] **WE-06** (P1, S) TRIM:
  - NVMe Dataset Management deallocate chuyển thành `F_PUNCHHOLE`.
  - Xong khi: xóa file 1 GiB trong guest Windows rồi chạy `Optimize-Volume -ReTrim` thì `du` của `disk.img` trên host giảm ít nhất 900 MiB; dữ liệu còn lại đọc đúng.
- [ ] **WE-07** (P1, M) Âm thanh: thiết bị USB Audio Class 2 (driver inbox) cho loa và mic qua Core Audio; quyền mic hỏi lúc cần; tắt tiếng theo máy.
- [ ] **WE-08** (P1, M) Host ngủ và thức:
  - Pause vCPU trước khi ngủ, resume sau.
  - Agent đặt lại giờ khi thức và sau revert.
  - Theo máy, tắt mặc định: giữ Mac không ngủ vì idle khi máy đó chạy (máy server, runner CI).
  - Gập máy hay pin yếu vẫn làm Mac ngủ; tùy chọn ghi rõ điều đó.
  - Xong khi: 50 chu kỳ ngủ/thức không lệch giờ quá 1 giây, mạng tự hồi; máy bật giữ thức thì `pmset -g assertions` có assertion của OSMates khi máy chạy và không còn khi máy dừng; tùy chọn ghi rõ gập máy vẫn làm Mac ngủ.
- [ ] **WE-09** (P1, M) Cuộn mượt và trackpad:
  - Wheel độ phân giải cao (Resolution Multiplier); ánh xạ Ctrl-click đúng.
  - Chuột tương đối cho game, giữ trong cửa sổ, Ctrl-Option để nhả.
  - Dùng trạng thái bắt bàn phím (`CaptureState`) và phím nhả Control-Option của UI-03 (ADR-0048).
- [ ] **WE-10** (P1, M) Pin và nguồn: ACPI battery (`PNP0C0A`, `_STA`, `_BIX`, `_BST`) và AC adapter (`ACPI0003`, `_PSR`) theo IOPowerSources của Mac, chuẩn hóa về 10.000 mWh; báo thay đổi qua event selector của generic event device như máy virt của QEMU; DSDT luôn có hai thiết bị, Mac không có pin thì `_STA` báo vắng mặt; guest không bao giờ thấy pin ở mức critical, Windows không làm gì ở mức critical, Mac sắp hết pin thì ngủ và giữ máy ảo; máy Virtualization.framework không có (không có API).
  - Xong khi: trên Mac có pin, Windows có `Win32_Battery` lệch không quá 1% so với Mac và `powercfg /batteryreport` liệt kê pin, Ubuntu trên engine có `/sys/class/power_supply/BAT0` và `ADP0` đúng phần trăm và nguồn; rút rồi cắm sạc thì cả hai đổi trong 5 giây; trên Mac không có pin, guest không thấy pin nào; nút nguồn vẫn tắt Windows và Debian.
  - Đã làm ([ADR-0050](adr/0050-hypervisor-battery.md)): `HostPowerSource` đọc `IOPSCopyPowerSourcesInfo` và nghe `kIOPSNotifyAnyPowerSource` trên queue riêng của worker; trang thanh ghi chỉ đọc ở `0x090D_0000` (`BSTA`, `BRTE`, `BCRG`, `PWRS`, `PSTA`); event selector ở `0x0908_0000`, đọc là xóa, bit 1 là nút nguồn, chỉ đặt khi driver của OS đã nhận interrupt (bật trong `GICD_ISENABLER` hoặc đã đọc selector từ lần reset trước) nên lần bấm lúc firmware bị bỏ, bit 8 đến 10 cho pin và adapter, vẫn một interrupt GSI 41; chỉ báo khi giá trị guest đọc thay đổi; serial pin theo `battery/0` của máy; answer file đặt `BATACTIONCRIT` khi chạy pin là 0 (Do Nothing). Byte AML của GED, pin, adapter và vùng thanh ghi trùng với `iasl` 20260930, `acpiexec` chạy `_STA`, `_BIX`, `_BST`, `_PSR`, `_BTP`, `_EVT` không cảnh báo. `reportsTheMacsBattery` với `OSMATES_PULL_ADAPTER` tính thời gian theo uevent `change` của ADP0, chỉ có khi `_EVT` notify, và kiểm cả lần cắm sạc lại trong lúc `vm pause`: uevent phải đến trong 5 giây sau `vm resume`.
  - Đã kiểm trên Mac mini (Mac16,11, không có pin): Ubuntu 26.04 trên engine không thấy power supply nào, kernel có `CONFIG_ACPI_AC` và `CONFIG_ACPI_BATTERY`; Debian vẫn tắt khi bấm nút nguồn qua event selector; windev không có thiết bị pin hay adapter và `Win32_Battery` trống, tắt agent rồi `vm stop` thì nút nguồn tắt Windows trong 4 giây (User32 1074 từ `winlogon.exe`, không có Kernel-Power 41 mới); lệnh `powercfg /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 0` của answer file chạy trên windev trả về 0 và WMI đọc lại chỉ số DC là 0, rồi đặt lại 2 như cũ; `HostPowerSourceTests/agreesWithPmset` chạy nhánh không có pin; `IntegrationTests.Windows` từ ISO 26300 qua `checksThePowerSupply` (không có pin, `BATACTIONCRIT` khi chạy pin là 0), tắt agent rồi `vm stop` thì nút nguồn tắt máy mới cài trong 9 giây, không có Kernel-Power 41; lần chạy dừng sau đó ở bugcheck 0xEF sau khi `osmates run --desktop` clone máy.
  - Còn lại: chủ dự án chạy một lần trên MacBook Apple silicon với macOS 27: `swift test --package-path Packages/OSMatesKit --filter HostPowerSourceTests` (`agreesWithPmset` so `HostPowerSource` với `pmset -g batt`, nguồn duy nhất không lấy từ `HostPowerSource`), rồi `OSMATES_PULL_ADAPTER=1` với `IntegrationTests.HypervisorEngine/reportsTheMacsBattery` rồi `IntegrationTests.Windows` (cần `OSMATES_WINDOWS_ISO`), rút và cắm sạc khi test nhắc; sau đó trên một máy Windows tạo bằng `osmates vm create` trên MacBook đó (test xóa máy của nó khi qua), đang chạy pin, `vm screenshot` thấy biểu tượng pin, để quá thời gian tắt màn hình khi chạy pin (`powercfg /q SCHEME_CURRENT SUB_VIDEO VIDEOIDLE`, chỉ số DC) thêm 30 giây, `vm screenshot` đen, `vm exec` vẫn đọc được `Win32_Battery`; đặt `BATLEVELCRIT` khi chạy pin cao hơn phần trăm hiện tại (`powercfg /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATLEVELCRIT <n>` rồi `powercfg /setactive SCHEME_CURRENT`), 2 phút sau Windows vẫn chạy và `vm exec` vẫn trả lời, rồi đặt lại giá trị cũ; `vm stop` tắt trong 28 giây; gửi model máy, kết quả `HostPowerSourceTests` và thời gian test in ra.
- [x] **WE-11** (P1, M) Secure Boot đúng như máy thật:
  - Windows Update và `Confirm-SecureBootUEFI` báo bật.
  - dbx hiện tại từ `microsoft/secureboot_objects`.
  - Thử luồng Windows tự cập nhật KEK và db 2023.
  - Xong khi: máy Windows mới từ ISO có `Confirm-SecureBootUEFI` True, `UEFICA2023Status` Updated và event 1808 sau một lần restart, Device security báo Secure Boot xanh; store trong bundle có đúng PK, KEK, db, dbx đó. Bản clone của windev đưa về store kiểu PC 2011 thì Windows tự thêm KEK 2023 (event 1043) và db 2023.
  - Đã làm ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)): PK là Windows OEM Devices PK do Microsoft giữ trong HSM, thay cho PK riêng đã bỏ khóa, nên Windows tự đổi KEK được như trên máy OEM; KEK giữ 2011 và 2023; db thêm Microsoft Option ROM UEFI CA 2023 (5 cert, 7636 byte); dbx là 26 hash arm64 mặc định cho firmware trong các template của Microsoft (`dbx_info_msft_latest.json` của `microsoft/secureboot_objects` commit `106458910883`, trùng `DefaultDbx.bin` của bản v1.7.0): 22 hash Windows tự áp dụng và 4 hash tùy chọn chặn boot manager Windows 10 1507 ký bằng PCA 2011, không có cert PCA 2011 hay SVN (thiết kế ghi 22, đổi vì máy mới như PC flash từ template); mọi list do GUID của Microsoft sở hữu; first logon đặt `AvailableUpdates` 0x5944 ngay trước lần shutdown. Chỉ máy mới được ghi store; máy đã chạy giữ store của nó.
  - Đã kiểm ngày 2026-10-13 trên bản clone của windev (24H2, 26100.9457) đưa về PK đó, KEK chỉ có CA 2011, db có PCA 2011, UEFI CA 2011 và Windows UEFI CA 2023 (boot manager của windev đã là bản 2023 nên phải giữ cert này): đặt 0x5944 và chạy task thì trong 18 giây có 1044, 1045, 1043 ("Secure Boot KEK update applied successfully") và 1808, `UEFICA2023Status` Updated, `AvailableUpdates` 0x4000; store sau đó có KEK 2K CA 2023 và đủ 5 cert db, đều của GUID Microsoft. Không có 1803. Debian 13 boot qua shim với store mới, Secure Boot bật.
  - Đã kiểm ngày 2026-10-14: `IntegrationTests.Windows` từ ISO 26300 có store đúng, Secure Boot bật, Device security báo "Secure boot is on" với dấu xanh; bước servicing đọc event 1808 trước khi Windows ghi, vì store mới đã đủ cert nên `UEFICA2023Status` là Updated trước khi task chạy (máy giữ lại có 1808 29 giây sau boot, `AvailableUpdates` 0x4000). Test nay chờ cả 0x4000 và 1808; trên clone của windev với store mới, `AvailableUpdates` 0x5944 và log System đã xóa, sau restart đọc được Updated không có 1808, bốn giây sau có 0x4000 và 1808.
  - Đã kiểm ngày 2026-10-14 sau khi sửa bước chờ: `IntegrationTests.Windows` từ ISO 26300 qua trọn trong 2800 giây: store, `Confirm-SecureBootUEFI`, Updated, 0x4000 và 1808 sau restart; ảnh `it-win-4967b4-device-security.png` (attachment) cho thấy Device security với "Secure boot is on" và dấu xanh, Security processor cũng xanh. Lần chạy đó còn bấm Return lúc cài (trước WE-13). Trên bản cuối, máy cài không phím từ lần chạy Integrate (`it-win-8c9801`) có PK Windows OEM Devices PK, KEK 2011 và 2023, 5 cert db, `AvailableUpdates` 0x4000, Updated, `WindowsUEFICA2023Capable` 2, 1808 năm phút sau lần start đầu, Device security xanh ở Secure boot, Security processor và Core isolation.
- [ ] **WE-12** (P1, M) TPM:
  - Ghi trạng thái nguyên tử, kiểm khi start, báo lỗi rõ.
  - Spike EK certificate và PPI cho `Get-Tpm` sạch lỗi.
  - Xong khi: BitLocker bật được với TPM, Windows có TCG event log của measured boot, và ổ vẫn tự mở khóa sau khi OSMates đổi firmware hay khóa Secure Boot, sau revert snapshot và di chuyển bundle; sửa một byte trong file trạng thái TPM thì `vm start` báo lỗi nêu file và cách xử lý.
  - Đã làm ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)): file trạng thái có header 48 byte (độ dài, SHA-256) trước blob của libtpms, ghi ra `<tên>.new` 0600 rồi `F_FULLFSYNC`, `rename`, `F_FULLFSYNC` thư mục; start và reset kiểm header, SHA-256 rồi `TPMLIB_ValidateState` trước khi libtpms chạy; ghi lỗi lúc máy chạy thì máy `paused` với lý do riêng (`tpmStateUnsaved`, hoặc ổ đầy) và thử lại mỗi 2 giây; snapshot chờ lệnh TPM đang chạy; revert đổi thư mục `tpm` bằng `RENAME_SWAP`; PPI 1.3 và MOR như máy virt của QEMU (vùng 1 KiB ở `0x0C00_5000`, `_DSM` trong `TPM0`); không có EK certificate ([spike S9](spikes/2026-10-13-s9-tpm-ek-ppi.md)).
  - Đã kiểm ngày 2026-10-13: bản clone của windev bị từ chối với "does not begin with OSMates' header" tới khi bọc header một lần, sau đó không còn event 15 của tpm.sys (engine của main: 6 đến 8 lần mỗi boot), `Get-Tpm` báo TpmReady và `PpiVersion` 1.3 (engine của main: lỗi 0x80284001), EK giữ nguyên. BitLocker bật với TPM, profile PCR 7 và 11, PCR7 binding `Bound`; mỗi lần boot có TCG log trong `C:\Windows\Logs\MeasuredBoot` khớp PCR. Ổ tự mở khóa sau restart, sau khi Windows tự đổi KEK và db (BitLocker 793, reseal), sau revert snapshot và sau khi dời bundle ra ngoài thư viện rồi start từ spec. Debian 13 đọc `ppi/version` 1.3; sửa một byte thì `vm start` báo "its state does not have the SHA-256 its header names" kèm file và hai cách xử lý; thư mục `tpm` chỉ đọc lúc Linux tắt thì máy `paused` với "the TPM cannot save its state to …: Permission denied", file giữ trạng thái cũ. Ngày 2026-10-14 `bootsLinuxWithSecureBootAndATPM` qua trọn trong 276 giây (Debian tới "Checked W+X" ở giây 0,23). Bốn lần trượt trước đó là lúc Debian boot chậm (87 và 126 giây mới tới dòng đó ở hai lần đo), triệu chứng của console PL011 ghi từng byte trên luồng vCPU khi ổ host bận: lần boot thứ hai không tới `login:` trong 180 giây, hoặc `vm stop` đến trước TPM2_Shutdown.
  - Còn lại: store do OSMates ghi lại từ host (cùng cert, khác thứ tự) làm PCR 7 đổi và BitLocker hỏi recovery key ("Secure Boot policy has unexpectedly changed"); `Suspend-BitLocker -RebootCount 1` trước thì máy boot và lần sau tự mở khóa. Vì vậy OSMates không ghi store của máy đã chạy; đổi khóa nào từ host sau này phải suspend BitLocker qua agent trước. OSMates không đổi firmware của máy đã có: mỗi bundle giữ `firmware.fd` chép lúc tạo, clone chép theo, bản EDK2 mới trong cache chỉ vào máy tạo sau; nên "sau khi OSMates đổi firmware" chưa có đường nào để đo. Đường cập nhật firmware cho máy đã có, nếu sau này làm, phải suspend BitLocker qua agent trước như khi đổi khóa. Ngày 2026-10-14 `IntegrationTests.Windows` qua trọn, cả `checksBitLocker` (BitLocker với TPM, profile PCR 7 và 11 dùng Secure Boot, TCG log; tự mở khóa sau restart, revert snapshot và dời bundle) và không có event 15. windev phải bọc header một lần trước khi chạy với bản này.
- [x] **WE-13** (P0, S) Bỏ phụ thuộc thời điểm bấm phím lúc cài: đặt `BootNext` tới `cdboot_noprompt.efi` có sẵn trên ISO của Microsoft, không sửa ISO (ADR-0024).
  - Xong khi: `IntegrationTests.Windows` cài từ ISO, console của lần cài có `BdsDxe: starting Boot0080 "Windows Setup"` ở lần khởi động đầu, không input nào gửi tới máy, SHA-256 của ISO không đổi; firmware không nạp được loader thì việc tạo máy dừng ngay và nêu lý do.
  - Đã làm ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md) điểm 3): đĩa trả lời là đĩa boot Setup. Nó có `bootmgr.efi`, `efi`, `boot`, `sources/boot.wim` chép từ ISO (mount chỉ đọc bằng `diskutil image attach --readOnly --nobrowse`, chép xong thì tháo), và `hdiutil makehybrid` lấy `efi/microsoft/boot/efisys_noprompt.bin` làm ảnh El Torito (platform 0xEF, no emulation), như `oscdimg` của Microsoft làm media không hỏi phím. Đĩa trả lời ở ổ quang thứ nhất, ISO ở ổ thứ hai; store có `Boot0080` "Windows Setup" trỏ tới ổ đó (`PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)`) và `BootNext`; Setup lấy `install.wim` từ ISO. Supervisor không gửi phím nào: chờ `BdsDxe: starting Boot0080 "Windows Setup"` trong 60 giây; console báo không nạp được hay không chạy được option đó thì việc tạo máy dừng ngay, nêu status của EDK2. ISO thiếu `efisys_noprompt.bin` thì dừng trước khi máy chạy. Khác thiết kế: loader không hỏi phím của chính ISO không chạy từ volume UDF của EDK2 (`Not Found`, `Invalid Parameter`, vì block của volume đó bắt đầu ở main descriptor sequence), nên đi đường đĩa boot riêng từ file của ISO như ADR-0024 đã nêu; ISO không đổi.
  - Đã kiểm ngày 2026-10-14, dừng giữa lúc cài: máy từ spec, đĩa trả lời 643 MiB và store của bản này, không input nào: lần boot đầu là `BdsDxe: starting Boot0080 "Windows Setup" from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)`, Setup hiện "Installing Windows 11" 5% sau 20 giây, 57% sau 8 phút, 12 GB ghi vào đĩa từ `install.wim` của ISO. `vm create` của bản này: đĩa trả lời 647 MiB, cùng dòng console, Setup 11% trong một phút, volume của ISO đã tháo; việc tạo máy bị xoá ở đó. SHA-256 của ISO trước và sau như nhau. Store có `Boot0080` trỏ tới cổng trống thì console ghi `BdsDxe: failed to load Boot0080 "Windows Setup" from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0): Not Found`, đúng dòng supervisor dựa vào.
  - Đã kiểm ngày 2026-10-14 ở bước Integrate: `IntegrationTests.Windows` từ ISO 26300 cài trọn trong 26 phút, lần boot đầu là `BdsDxe: starting Boot0080 "Windows Setup"` 10 giây sau start, supervisor không gửi phím nào, đĩa trả lời 678.596.608 byte, volume của ISO đã tháo, SHA-256, cỡ và mtime của ISO không đổi; lần boot 2 và 3 vào Windows Boot Manager không dừng ở "Start boot option". Suite dừng sau đó ở bước `stopsWithTheDisplayOff` của FX-18 vì guest giữ phím Windows trái khi cửa sổ của máy nằm trên màn hình chủ dự án (không do bản này); các bước TPM, BitLocker, revert và dời bundle sau đó kiểm tay trên máy giữ lại đều qua.
- [ ] **WE-14** (P1, M) Soak mỗi bản phát hành:
  - 100 lần restart guest, 20 lần cold boot.
  - Một bản cập nhật tích lũy và một feature update.
  - Chạy trên M1 tới M5.
- [ ] **WE-15** (P1, S) Báo mức nhàn rỗi và năng lượng theo VM bằng `hv_vcpu_get_wait_for_interrupt_time` (macOS 27).
- [ ] **WE-16** (P1, L) USB passthrough cho Windows:
  - Spike `AAUSBAccessory` trả `IOUSBHostDevice` độc quyền, chuyển qua xHCI của engine.
  - Thiết bị gắn lúc Windows đang chạy có driver như gắn lúc máy tắt.
  - Mở interface lỗi `kIOReturnNotReady` thì chờ thiết bị sẵn sàng rồi mở lại.
  - Không có API để app xin thiết bị: cửa sổ máy và `vm usb` chỉ tới chỗ chọn trong menu Virtual Machine Accessories của macOS.
  - Thiết bị cùng loại hiện kèm serial.
  - Nhớ thiết bị theo vendor/product/serial; gắn và tháo qua CLI/MCP.
  - Xong khi: ổ USB và một thiết bị HID gắn lúc Windows đang chạy có driver trong 10 giây, tháo rồi gắn lại vẫn vậy; khi chưa có thiết bị nào được cấp, cửa sổ máy và `vm usb` nêu menu Virtual Machine Accessories; hai thiết bị cùng vendor và product hiện serial khác nhau.
- [ ] **WE-17** (P2, M) Bảng ACPI PPTT, IORT, DBG2; topology CPU; vCPU chạy ở QoS P-core.
  - Phần QoS đã làm ([ADR-0070](adr/0070-engine-threads-run-at-user-initiated-qos.md)): macOS không có API đặt luồng lên P-core, Apple khuyên dùng QoS, nên luồng vCPU, reset, I/O NVMe, hai luồng của cổng serial USB, queue nhận của virtio-net và queue của vmnet chạy QoS user-initiated, ở mọi máy engine dù có cửa sổ hay không; worker trả lời request của osmatesd ở QoS user-initiated; worker vẫn giữ activity chống App Nap của ADR-0053.
  - Kết quả phần QoS (2026-10-22, clone của base Windows 4 vCPU, bản Debug, xen kẽ với bản của main, load average 4 đến 19): guest bận thì 4 luồng vCPU của worker ở mức ưu tiên 37 (main: 31), `IntegrationTests.HypervisorEngine.runsItsVCPUsAtUserInitiatedQoS` qua trên Ubuntu 4 vCPU (main trượt); 12 luồng QoS mặc định chiếm mọi core của Mac thì fio 4K ngẫu nhiên QD32 giữ 77k đến 81k IOPS, 98 đến 108% lúc rảnh (main: 11k đến 14k, 13 đến 23%), bước `disk` của suite Windows qua ngưỡng 70% (main trượt). Giá phải trả: guest bận trên cả 4 vCPU thì một việc 12 luồng QoS mặc định trên Mac chạy lâu gấp 1.9 lần lúc một mình (main: 1.0 đến 1.4 lần); guest bận trên 12 vCPU, bằng số core của Mac, thì việc đó lâu gấp 7 đến 18 lần (main: như lúc một mình); chủ dự án xem lại quyết định chạy mọi máy ở user-initiated với các số này.
  - Độ trễ điều khiển (p50 của 20 lần, Windows 12 vCPU bận ở mức ưu tiên idle): chỉ nâng luồng vCPU thì `vm exec` và `vm screenshot` lâu gấp 2.7 đến 3.5 lần lúc guest rảnh (151 đến 175 ms và 541 đến 643 ms; main: 53 đến 62 và 166 đến 169), nên worker trả lời request ở QoS user-initiated: còn 87 ms và 189 ms.
  - Còn lại: các bảng ACPI, cache trong SMBIOS và topology CPU (cùng bộ đo mức bận của WE-15) ở các PR sau.
- [ ] **WE-18** (P2, L) Nhiều màn hình: nhiều scanout virtio GPU, mỗi scanout một cửa sổ.
- [ ] **WE-19** (P2, M) 120 Hz: EDID có timing 120 Hz, nhịp khung theo ProMotion.
- [ ] **WE-20** (P2, S) Đổi kích thước ở màn hình đăng nhập và lời nhắc UAC, nơi desktop Winlogon từ chối helper của người dùng: một helper LocalSystem trên desktop đó, sau một probe trên windev (ADR-0044). Màn hình khóa đã nhận thay đổi.
- [ ] **WE-21** (P1, S) Danh tính CPU của guest trên engine cố định theo máy:
  - Tên CPU, tần số và các trường khác của SMBIOS type 4 ghi vào cấu hình lúc tạo, không đổi theo bản OSMates hay theo Mac đang chạy máy.
  - Processor ID của SMBIOS lấy MIDR lúc tạo máy, không đọc lại từ vCPU 0 mỗi lần start; MIDR_EL1 của vCPU cũng giữ nếu Hypervisor.framework cho đặt.
  - Xong khi: `Win32_Processor` Name và MaxClockSpeed không rỗng và giữ nguyên qua stop và start, revert, di chuyển bundle, và qua một build có giá trị mặc định khác; chỉ đổi khi người dùng chọn.
- [ ] **WE-22** (P1, S) RAM của guest trên engine cấp bằng `hv_vm_allocate` thay cho `mmap` (`HypervisorMachine`, `OSMatesStateProbe`).
  - Vùng `mmap` rồi `hv_vm_map` tính hai lần trong `phys_footprint` của worker, số Activity Monitor hiện, mỗi trang cả host lẫn guest đã ghi; vùng của `hv_vm_allocate` chỉ tính một lần.
  - Snapshot RAM và khôi phục của WE-03 (`MemoryImage`) đọc ghi vùng đó như cũ; LX-11 dùng cùng đường.
  - Xong khi: máy Ubuntu 4 GiB trên engine đọc 4 GiB từ đĩa rồi ghi hết RAM của nó: `phys_footprint` của worker tăng không quá 4,2 GiB từ lúc boot xong, số của bản trước khi sửa ghi vào ADR; `restoresEveryRegisterAndTheGIC` và bước `snapshot-revert` của `IntegrationTests.Windows` vẫn qua.

Windows guest:

- [ ] **WG-01** (P0, L) Clipboard text, ảnh, file:
  - Đi qua service agent và một helper trong phiên người dùng.
  - Bật/tắt theo máy, mặc định tắt cho VM của agent.
  - Hiện tình trạng kênh clipboard.
  - Đã làm ([ADR-0045](adr/0045-clipboard.md)): mỗi máy có `clipboard` off/to-guest/to-mac/both; máy Windows tạo bằng CLI mặc định both, máy do MCP tạo hay clone, `vm_run`, spec file và guest khác mặc định off. Đổi khi máy đang chạy qua `osmates vm set` hoặc menu Clipboard trên toolbar (`MachineSettingChange`: worker áp dụng trước, `osmatesd` ghi sau). Mac sang guest chỉ khi Edit > Paste (⌘V) trong cửa sổ máy, guest sang Mac khi cửa sổ đang key; text, ảnh (PNG rồi CF_DIBV5) và file (luồng tar qua agent chạy như user, tối đa 1 GiB và 1000 mục). Session helper thường trú với cửa sổ message-only và pipe overlapped; `clipboard/watch`, `read`, `write`, `set`, `-32009`, và `-32008` nêu tên người dùng khi màn hình khóa. Nội dung từ Mac hay bị đánh dấu concealed không đọc cho agent; `vm_read_clipboard`, `vm_write_clipboard`, `osmates vm clipboard`; tình trạng kênh trong `vm info`, toolbar và Dock.
  - File phía guest đi qua `osmates-agent archive` của chính agent, chạy như user: `tar.exe` của Windows chỉ nhận tên trong ANSI code page nên bỏ qua tên có emoji hay chữ Việt. Helper chờ clipboard yên 300 ms rồi mới đọc, vì đọc ngay làm 8/10 lần copy của .NET (`SetDataObject` có flush) thất bại.
  - Helper mô tả clipboard nó vừa set từ chính dữ liệu đã set, không mở lại clipboard: phím dán tới guest trong vòng 1 ms sau khi set, và khi helper đọc lại cho watch (cửa sổ đang key) thì Notepad dán rỗng, 8/8 khi cửa sổ key với 690 KB qua `vm type --method paste`; sau khi sửa 10/10, và 5/5 lần ⌘V.
  - Đã kiểm: 81 test Windows của agent chạy trên windev như LocalSystem; bằng tay trên windev (text, ảnh, file tên emoji và tiếng Việt hai chiều, giới hạn 1 GiB, ba hướng chia sẻ, concealed, khóa màn hình, đăng xuất, helper thoát sau 60 giây) và macdev (`vm set` bị từ chối, `pbcopy`, `vm type --method paste`, không có menu Clipboard).
  - Còn lại: `IntegrationTests.Windows` từ ISO (`checksTheClipboard`), và ⌘V do người bấm trên một Mac có bật cảnh báo đọc pasteboard.
- [ ] **WG-02** (P0, L) Đưa file vào và ra:
  - Kéo thả host vào guest và ngược lại qua agent.
  - Shared folder chuẩn như QEMU: thiết bị virtio-fs trong engine, driver `viofs` của virtio-win và WinFsp (ngoại lệ FLOSS áp dụng cho MIT).
  - Spike trước: `viofs` ARM64 có chữ ký Microsoft trong virtio-win không.
  - Kết quả spike S8: có, ký attestation như `netkvm`. `virtiofs.exe` cần WinFsp; driver ARM64 của WinFsp 2.1 cũng ký attestation ([báo cáo](spikes/2026-10-09-s8-virtio-win-arm64.md)).
  - Không dùng WebDAV: giới hạn cỡ file và lỗi khóa.
  - Đường dẫn trong share cho kéo thả và clipboard, theo ổ đĩa của share; share thêm và bớt qua `MachineSettingChange` và `osmates vm set` ([ADR-0045](adr/0045-clipboard.md)).
  - Đã làm ([ADR-0043](adr/0043-shared-folders.md)): mỗi máy engine có thiết bị virtio-fs tag `osmates` (slot sau virtio-net, tối đa 27 đĩa); `OSMatesFUSE` phục vụ FUSE 7.31 trong worker, gốc chỉ đọc mỗi share một thư mục, node theo parent, tên và inode, không theo link, chỉ mở file thường và thư mục, share chỉ đọc trả `EACCES` và không hiện quyền ghi. `osmates vm set --share tên=thư mục [--read-only] --unshare tên` đổi lúc chạy (worker áp dụng trước, `osmatesd` ghi sau), không có tool MCP, clone giữ share, `vm_run` và `osmates run` không có; máy VZ từ chối tới DV-02; thư mục không được chứa hay nằm trong thư viện máy hoặc cache image. First logon cài `viofs`, WinFsp 2.1 (MSI nguyên bản, ngoại lệ FLOSS) và service `VirtioFsSvc` start=auto như upstream, có failure action khởi động lại sau 5 giây như service của agent, và tắt hibernation (`powercfg /hibernate off`, kéo theo Fast Startup). Kéo file từ Finder vào cửa sổ máy Windows: file trong share đi bằng đường dẫn trên ổ của share, file khác copy vào guest rồi agent thả bằng OLE (`drop/files`) đúng điểm thả; clipboard của cửa sổ cũng đưa file trong share bằng đường dẫn cả hai chiều, còn `vm clipboard read --files` và `write --files` luôn copy.
  - Đã làm: cửa sổ máy engine chuyển con trỏ của người dùng vào tablet USB của guest khi cửa sổ đang key (di chuyển, năm nút, bánh xe; một dòng của chuột hay 40 điểm của trackpad là một nấc), con trỏ Mac ẩn trên khung vì guest tự vẽ con trỏ; bàn phím, kể cả phím bổ trợ, có từ UI-03 ([ADR-0048](adr/0048-the-machine-window.md)). Kéo file trong Windows ra khỏi cửa sổ: runner giữ lượt input và gọi `drag/files` `{x, y}`; helper mở cửa sổ phủ mọi màn hình, topmost, không nhận focus, alpha 1, đăng ký OLE drop target, nhích con trỏ một pixel để OLE đưa cuộc kéo tới, đọc `CF_HDROP` trong `DragEnter`, luôn trả `DROPEFFECT_NONE` rồi nhả nút bằng `SendInput` nên cuộc kéo trong guest kết thúc mà không thả gì. File trong share sang Mac bằng đường dẫn của nó; file khác thành file promise, trong giới hạn của clipboard, copy bằng `archive` của agent lúc người dùng thả, giải nén vào thư mục ẩn cạnh chỗ thả rồi chuyển vào.
  - `virtiofs.exe` mở gốc ổ bằng `LOOKUP .`, và xóa file lúc đóng handle nên WinFsp bỏ mất lỗi: server nhận `.` và `..` chỉ ở `LOOKUP`, share chỉ đọc không hiện quyền ghi để WinFsp từ chối xóa.
  - `virtiofs.exe` chết (access violation ở `Flush`, +0x28cc) khi cả volume bị flush, vì WinFsp gọi `Flush` không có file. Windows flush mọi volume trước khi hibernate, và Fast Startup hibernate kernel lúc shutdown: sau `vm stop` và `vm start` (resume, không boot lại) `VirtioFsSvc` dừng, mất ổ share. `disk/flush` của agent trước snapshot cũng flush mọi ổ fixed. Sửa: first logon tắt hibernation, agent chỉ flush volume có extent trên đĩa, và service tự khởi động lại khi chết.
  - Đã kiểm bằng tay trên windev (Windows 11 24H2, Secure Boot bật), chạy đúng các lệnh first logon: `viofs` và driver WinFsp nạp, không có lỗi Code Integrity; `VirtioFsSvc` tự chạy khi boot; `Z:` nhãn `osmates` cho cả LocalSystem và desktop người dùng; file 1 GiB khớp SHA-256 sau khi đọc, copy và đổi tên trong guest; tên tiếng Việt và khác hoa thường đều mở được; share chỉ đọc từ chối ghi và xóa (Access denied); link và pipe lỗi ngay; share thêm và bớt bằng `vm set` hiện ở lần liệt kê kế tiếp; test `drops_files_on_the_window_at_the_point` của agent chạy như user. Trên macdev `vm set --share` bị từ chối và nêu DV-02.
  - `IntegrationTests.HypervisorEngine` (`servesSharesThroughVirtioFS`, client virtiofs của Ubuntu) pass.
  - Đã kiểm trên windev với build này: `FlushFileBuffers` trên `\\.\Z:` làm `virtiofs.exe` chết đúng offset +0x28cc như lần `vm stop` trong suite; có failure action thì service chạy lại sau 5 giây; `powercfg /hibernate off` bỏ cả Hibernate và Fast Startup, `vm stop` rồi `vm start` boot lại (LastBootUpTime đổi), service chạy và đọc được share; `snapshot create` giữ nguyên PID của service. Test Windows của agent: `takes_the_files_of_a_drag_at_the_pointer` và `drops_files_on_the_window_at_the_point` như user trên desktop (5 lần liền pass), `tells_the_guests_volumes_from_the_shares` như LocalSystem. `IntegrationTests.HypervisorEngine` pass cả suite.
  - Lỗi đọc in-page của `viofs` (FX-25) không giữ WG-02 mở, theo tiêu chí của FX-25.
  - Còn lại: `IntegrationTests.Windows` từ ISO (`checksTheShares`, cùng kiểm boot mới sau `vm stop` và service còn chạy sau snapshot). Chủ dự án kiểm bằng tay với chuột thật trên windev: kéo một file trong share và một file ngoài share từ Finder vào cửa sổ, xem subtitle và Explorer; kéo một file trong share và một file trên desktop của Windows ra một cửa sổ Finder, xem file trong share sang bằng đường dẫn của nó và file kia được copy; một share trong ~/Documents, cho phép một lần và từ chối một lần ở hộp thoại quyền của macOS, rồi `vm info` nêu share bị bỏ ra.
- [x] **WG-03** (P0, M) Chạy trong phiên người dùng:
  - Exec chạy trong desktop của người đang đăng nhập (`WTSQueryUserToken`, `CreateProcessAsUser`), bên cạnh LocalSystem.
  - Chọn kiến trúc arm64/x64.
  - Đây là điều kiện cho a11y và clipboard.
  - Đã làm ([ADR-0041](adr/0041-programs-on-the-users-desktop.md)): agent Windows tạo chương trình trong phiên người dùng qua một session helper (`WTSQueryUserToken`, `CreateProcessAsUserW`, named pipe có ACL + nhãn, không kế thừa handle qua phiên), chọn kiến trúc arm64/x64 khi tạo, clipboard đi qua cùng helper; `process/start` nhận `desktop`/`architecture`, `-32008` khi không ai đăng nhập, phía host, MCP và CLI; agent từ chối field lạ và từ chối `.bat`/`.cmd`. Linux và macOS còn trả `-32007` cho hai field (LX-03, MG-03).
  - Đã kiểm bằng tay trên windev (Windows 11 24H2) mọi bước `IntegrationTests.Windows` làm cho desktop, kiến trúc, vòng đời, elevation, khóa màn hình, ngắt phiên, đăng xuất và `osmates run --desktop`; trên macdev `--desktop`/`--arch` trả không hỗ trợ. Kết quả: `IntegrationTests.Windows` từ ISO 26300 pass cùng lần chạy của WE-05 (43 test trong 15 suite); `IntegrationTests.MacOS` chưa chạy.
- [ ] **WG-04** (P0, M) Hồ sơ bàn phím:
  - Xong khi: test ánh xạ ANSI, ISO, JIS và hai kiểu phím tắt pass; `IntegrationTests.Windows` từ ISO: ô text nhận đúng ký tự với layout Đức và Nhật; UI test: ⌘C ra Ctrl+C với kiểu Mac và Win+C với kiểu PC, ⌘Tab và ⌘Space vào guest khi đã bắt bàn phím.
  - Kiểu Mac (map Cmd sang Ctrl) hoặc kiểu PC; menu Keys (Ctrl+Alt+Del, Win, PrintScreen).
  - Bắt Cmd+Space, Cmd+Tab khi đã bắt bàn phím; layout ISO và JIS đúng.
  - Menu Keys với danh sách cố định theo hệ điều hành đã có từ UI-03 (ADR-0048); còn hồ sơ, phím hệ thống khi đã bắt và ISO/JIS, dùng `KeyRouter` và `MacKeyCodes`.
  - Đã làm ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)): máy Windows và Linux có `shortcuts` (`mac` mặc định, `pc`), đổi lúc chạy qua Machine > Keyboard Shortcuts, cuối menu Keys và `osmates vm set --shortcuts`; kiểu Mac: ⌘ là Ctrl, ⌘Tab giữ Alt, ⌘Space bấm phím Windows hay Super, ⌘Q là Alt+F4 trên Windows; kiểu PC: ⌘ là phím Windows. Phím của agent đi đúng tên. Full screen đã bắt bàn phím tắt ⌘Tab của Mac không cần quyền; còn lại dùng `PushSymbolicHotKeyMode` khi worker có quyền Accessibility, chỉ xin qua Allow System Shortcuts… sau một alert nói rõ cái giá. Phím theo loại bàn phím của event (ANSI, ISO, JIS), bàn phím engine khai usage tới 0xFF, tên phím theo mã W3C. Send Keys thêm Ctrl+Shift+Esc, Win+L/R/E/D/Shift+S và menu phím Mac không có.
  - Sửa phím Windows trái bị giữ trong guest khi verify WE-11: theo code cũ và probe (chưa tái hiện được), view của engine tự nhận phím ngoài `KeyRouter`, nên phím đó không được nhả khi cửa sổ mất key. Nay mọi phím qua router, router nhả cả nút chuột khi hết bắt bàn phím, nhả phím bổ trợ mà Mac đã nhả ở nơi khác, nhả phím và nút chuột đang giữ khi một menu mở hay cửa sổ bắt đầu bị kéo, và `hold_key` bị hủy vẫn nhả phím. Verify trên windev thấy phím Windows trái do agent giữ (`key_down`) cũng làm Windows không bao giờ hết idle và còn giữ qua pause và restart `osmatesd`: nay runner ghi lại phím và nút mà hành động của agent để xuống, nhả chúng khi máy pause (trước pause của người dùng khi không có input nào đang chạy, vì Virtualization.framework tự nhả bàn phím lúc pause nhưng không nhả chuột) và khi phiên của worker với `osmatesd` kết thúc.
  - Còn lại: `IntegrationTests.Windows` từ ISO (`checksTheKeyboardLayouts`) ở bước Integrate; chủ dự án kiểm: ⌘Tab qua cửa sổ engine đã bắt bàn phím vài lần, rồi `GetAsyncKeyState` không còn phím nào giữ; `KeyboardShortcutsUITests` chạy hai lần, trước và sau khi cho phép Accessibility, lần sau kiểm cả ⌘Tab về lại Mac khi nhả bàn phím (chủ dự án); giữ một phím rồi mở menu Machine, menu chuột phải của toolbar, hoặc kéo thanh tiêu đề, rồi nhả phím: trong Windows không còn phím nào giữ hay lặp (`GetAsyncKeyState`) (chủ dự án); trên macdev, ⌘Tab và ⌘Space vào guest khi đã bắt bàn phím và trả lại Mac khi nhả, cửa sổ không có Keyboard Shortcuts (chủ dự án); kiểm tay với bàn phím Apple ISO và JIS thật nếu có.
- [ ] **WG-05** (P1, M) Answer file nhiều lựa chọn:
  - Ngôn ngữ (cần ISO của Microsoft bằng ngôn ngữ đó), edition (Pro, Education; Home khi người dùng nhập key). Microsoft chỉ có bản Enterprise eval x64.
  - Múi giờ và layout bàn phím theo host.
  - Xong khi: `IntegrationTests.Windows` từ ISO đa edition Arm64 của Microsoft cài Education với vùng và layout khác US và múi giờ của Mac; qua agent, edition, ngôn ngữ, vùng, layout và múi giờ khớp lựa chọn; Home chỉ cài khi có key người dùng nhập.
- [ ] **WG-06** (P1, S) ISO do người dùng tự tải:
  - App mở trang tải chính thức của Microsoft và nhận file kéo vào.
  - Kiểm build từ 26100 trở lên, Arm64, edition có trong ISO.
- [x] **WG-07** (P1, M) Agent tự cập nhật: worker chỉ dùng agent đúng build của app, bản khác thì đẩy bản của app qua chính agent rồi mới phục vụ (ADR-0040).
  - Kết quả: integration `AgentUpdate`, `MacOS` và `Windows` thay agent của protocol khác bằng bản của app; windev và macdev lên build mới rồi hạ về build cũ. Trên Windows, agent mới không trả lời trong 60 giây thì bản cũ được đặt lại và báo lý do. Từ sự kiện `updating` đến khi agent mới trả lời: khoảng 3 giây trên Linux, 9 đến 23 giây trên macOS, 1 đến 13 giây trên Windows.
- [x] **WG-08** (P0, L) A11y tree qua UIA từ helper trong phiên: phần tử có ref, khung theo tọa độ screenshot, giới hạn độ sâu và số node; `set_value`, `invoke`.
  - UIA chạy trong session helper thường trú của [ADR-0045](adr/0045-clipboard.md).
  - Đã làm ([ADR-0058](adr/0058-windows-accessibility-tree.md)): helper thường trú per-monitor aware v2, UIA trên một thread MTA riêng không có cửa sổ (crate `windows` 0.62.2, `IUIAutomation2`, ControlView walker với cache request, mỗi phần tử một lần gọi); timeout của UIA theo thời gian còn lại, lời gọi kẹt quá hạn 2 giây thì helper trả lời rồi tự kết thúc. Root là chuỗi GetWindow cộng các con của root UIA mà chuỗi thiếu (Start, Search, taskbar), scope focused theo phần tử focus của UIA; cửa sổ admin hiện `denied`, cửa sổ treo `unresponsive`, ghost hiện như Windows vẽ; khung là pixel vật lý trừ gốc màn hình GPU. Agent: `accessibility/tree` và `accessibility/act`, ref cũ trả `-32010`, lời nhắc UAC trả `-32008` có `prompt`; Linux và macOS trả `-32007`. MCP `screen_elements` (read-only) và `element_action` (operator), CLI `osmates vm elements` và `osmates vm act`; chữ của guest được escape khi in. Bước `elements` sau `clipboard` trong suite Windows.
  - Đã kiểm với agent cuối (`7114eb2e`) trên một clone của `winbase-409f8a5` (đã xóa) ở 2880x1800 scale 2: test Windows của agent qua LocalSystem 146/147 (`set_mode_reads_back_the_source_mode` cần desktop và qua ở đó), 6 test desktop qua 5 lần liền ở scale 2 và một lần ở scale 1, cả bộ `--ignored` một lần (trước đó hai test hỏng 3/7 lần vì đọc form trước khi WinForms hiện nó, nay chờ form và nút hiện); menu File của Notepad mở bằng `expand` chỉ hiện một lần, là root, mỗi mục một ref và chỉ một mục `focused` (trước đó mỗi mục hiện hai lần, lần thứ hai dưới island của Notepad). Với agent trước bản sửa đó (`f33cc68f`): test ghost thấy ghost mỗi lần, và `vm elements` liệt kê ghost là cửa sổ "(Not Responding)" của `dwm.exe`, không có con, đứng trước form treo `unresponsive`. Làm tay đủ 28 kiểm tra của bước `elements`: cây Notepad 42 phần tử trong 55 ms, Settings 119 trong 161 ms, `set_value` đọc lại đúng và OCR thấy chữ trong khung, `invoke` chọn mục điều hướng, click giữa ô tìm kiếm cho nó focus, ref của Notepad đã đóng là cũ, cửa sổ treo `unresponsive` và clipboard trả lời trước cây (0,32 giây so với 0,74 giây), lời nhắc UAC trả `-32008` rồi winver admin hiện `denied`. Bước `elements` sửa theo lần chạy đó: chờ document của Notepad, mở Notepad qua shell (`notepad.exe` chạy thẳng trong job không để lại Notepad nào), mỗi lần chạy ghi chữ riêng. Trước đó, với agent trước các bản sửa, Claude Code qua `osmates mcp` gõ một dòng vào Notepad chỉ bằng hai tool mới.
  - Kết quả: `IntegrationTests.Windows` trên một clone của `winbase-409f8a5` ở 2880x1800 scale 2 qua đủ 21 bước đã chọn trong một lần chạy, có `elements` (19 giây): cây Notepad 43/46 phần tử trong 66 ms, Settings 113/113 trong 106 ms, màn hình có cửa sổ treo 209/210 trong 756 ms, clipboard trả lời sau 0,37 giây và cây sau 0,89 giây. Chạy lại tay với agent cuối: Claude Code 2.1.302 ở print mode qua `osmates mcp` ghi vào document của Notepad bằng `set_value` (Verified) rồi đọc lại.
  - Xong khi: `IntegrationTests.Windows` ở 2880x1800 scale 2 đọc cây của Notepad và Settings không bị cắt vì hết giờ; `set_value` vào ô của Notepad và ô tìm kiếm của Settings thì cây đọc lại đúng giá trị; `invoke` một mục điều hướng của Settings chọn mục đó; ref của cửa sổ đã đóng bị từ chối là cũ; lời nhắc UAC trả `-32008`.
- [ ] **WG-09** (P1, S) Snapshot tự động trước khi đổi driver trong guest; ramfb làm đường lui khi viogpudo hỏng.
- [ ] **WG-10** (P1, S) Kiểm D3D9, D3D11 và D3D12 trên WARP với viogpudo (dxdiag, WebView2 trong WPF, Edge), và OpenGL của một app x64 qua lớp OpenGL trên D3D12 của Microsoft nếu có cho Arm64, rồi ghi kết quả.
  - Xong khi: ADR ghi kết quả của dxdiag, WebView2 trong WPF, Edge và một app x64 dùng OpenGL, kèm phiên bản OpenGL app đó thấy; nếu lớp OpenGL trên D3D12 không có cho Arm64 thì ADR ghi vậy.
- [ ] **WG-11** (P1, M) Import Windows từ máy ảo có sẵn: reader VMDK và định dạng đĩa của các app phổ biến trên Mac, giữ SMBIOS UUID để không mất activation.
  - Xong khi: máy Windows 11 Arm64 từ VMDK và từ định dạng của hai app phổ biến khác import rồi boot được; `Win32_ComputerSystemProduct` giữ UUID cũ và `slmgr /dli` báo cùng trạng thái license trước và sau import.
- [ ] **WG-12** (P2, S) Ghi rõ về activation: OSMates không kích hoạt hộ; clone và di chuyển ảnh hưởng ra sao.
  - Xong khi: Windows đã kích hoạt vẫn kích hoạt sau khi revert snapshot và di chuyển bundle.

Chung:

- [ ] **NW-03** (P0, M) Khởi động mạng chắc trên macOS 27.x:
  - Timeout và lỗi rõ quanh `vmnet_network_create` và lúc interface start, nêu nguyên nhân phía host (Internet Sharing treo, firewall).
  - Trên 27.0.x, khi không gì giữ tham chiếu của pf (stealth mode tắt, là mặc định), `pfd` thoát không trả lời, Internet Sharing kẹt và `vmnet_network_create` chờ mãi.
  - Lỗi nêu điều đó và cách người dùng tự tránh: bật stealth mode trong System Settings rồi khởi động lại Mac. OSMates không tự đổi firewall.
  - Máy, clone và `osmates run` không bao giờ chạy im lặng khi không có mạng hay giờ chưa đồng bộ.
  - Xong khi: ma trận test trên cả hai engine (firewall stealth mode bật và tắt, stealth mode tắt ngay sau khi Mac khởi động lại, Internet Sharing bị giết lúc start, VPN full-tunnel): máy có mạng, hoặc dừng với sự kiện nêu lý do trong 30 giây; `vm_run` báo thiếu mạng hay lệch giờ.

### M3. App GUI MVP

- [ ] **UI-01** (P0, L) Cửa sổ thư viện:
  - Danh sách, trạng thái, ảnh thu nhỏ từ screenshot gần nhất, tìm kiếm.
  - Tạo, start, stop, xóa có xác nhận.
  - Xong khi: từ app, không dùng CLI: thấy mọi máy với hệ điều hành, trạng thái và ảnh màn hình gần nhất, tìm theo tên, start, shut down, mở lại cửa sổ và xóa có xác nhận; máy hay việc tạo máy bắt đầu từ CLI hiện trong app trong 1 giây.
  - Đã làm ([ADR-0047](adr/0047-library-window-and-machine-creator.md)): `Window` thư viện là scene chính với `NavigationSplitView`, sidebar có tìm kiếm theo tên, hệ điều hành và trạng thái; Start ⌘R, Shut Down ⇧⌘R, Show Window, Delete… ⌘⌫ qua menu Machine, toolbar và context menu; Return hay double-click start hoặc mở cửa sổ; alert xóa là `NSAlert` không có nút mặc định; Settings dạng tab với pane General; module `OSMatesPresentation` (`LibraryModel` theo sự kiện của daemon, thêm `created`, `deleted`, `creationStarted`, `creationInterrupted`); `library()` gộp worker cài đặt vào việc tạo máy; thumbnail tối đa 960 px từ frame của stream đang chạy hoặc một lần chụp, daemon ghi `thumbnail.png` vào bundle; worker hiện lại cửa sổ khi được nhường activation hay bấm Dock; icon app `OSMates.icon` (Icon Composer) chờ chủ dự án duyệt.
  - Kết quả: `make test` pass 1025 test Swift và 125 test của agent; plan UnitTests qua Xcode MCP có 1222 test, 1219 pass, 3 bỏ qua; `IntegrationTests.Library` pass cả 5 test trên macOS 27.0 (26A428), trước khi rebase lên WG-02.
  - Còn lại, chặn UI-01: `make uitest` chưa chạy được test nào ("The test runner hung before establishing connection"): Automation Mode tắt, testmanagerd không mở control session, màn hình khóa. Chủ dự án khởi động lại testmanagerd (hay log out), bật Automation Mode, mở khóa màn hình, rồi chạy `make uitest` cho `LibraryUITests` và audit accessibility.
  - Còn lại: chạy lại `IntegrationTests.Library` và `IntegrationTests.HypervisorEngine` trên bản đã rebase lên WG-02; `make build-tests` cho plan UITests; đo chi phí thumbnail (một lần chụp 960 px và một lần scale frame của stream trên máy Virtualization.framework) khi app active trên màn hình mở khóa; bước tay trên windev và macdev; VoiceOver và Full Keyboard Access.
- [ ] **UI-02** (P0, L) Trình tạo máy:
  - Chọn OS, danh mục image, chọn ISO/IPSW, CPU, RAM, đĩa, màn hình, tài khoản (mật khẩu vào Keychain), vị trí lưu.
  - Kiểm dung lượng trống; tiến độ có hủy; tải tiếp sau khi thoát.
  - Xong khi: từ app, không dùng CLI: tạo máy Debian, Ubuntu, Fedora, macOS từ Apple và từ IPSW, Windows từ ISO nằm trong Downloads mà osmatesd và worker không hỏi quyền; form từ chối giá trị sai và thiếu chỗ trước khi tải; tiến độ có hủy; việc tạo tiếp tục sau khi thoát app, và việc tải tự chạy tiếp sau khi daemon khởi động lại.
  - Đã làm ([ADR-0047](adr/0047-library-window-and-machine-creator.md)): sheet hai bước; `MachineTemplate` và luật `MachineRequest.problems` trong domain, CLI và MCP dùng chung; giới hạn CPU, RAM theo engine (`HostCapacity`); file cài đặt client mở rồi trao descriptor qua XPC, daemon copy bằng `fcopyfile`, không clone vì trên macOS 27 `fclonefileat` file trong Downloads làm hệ thống hỏi quyền cho app của osmatesd và đứng chờ (vùng xám ADR-0002 có canary `IntegrationTests.Library` và fallback gửi lại path); IPSW được kiểm phiên bản và yêu cầu sau khi copy, form dùng mức tối thiểu của template; kiểm chỗ bằng `volumeAvailableCapacityForImportantUsage` trước khi tải hay copy; tiến độ theo bước, hủy dừng thật việc tải và việc cài; việc tạo được ghi `creation.json` cùng mật khẩu trong Keychain từ đầu, daemon khởi động lại thì tải tự chạy tiếp và worker cài đặt nối lại; `vm create --resume`, `vm delete` cho việc tạo, `vm_create` với `resume`.
  - Kết quả: canary `handsInstallationFilesWithoutAPrivacyRequest` pass: osmatesd copy qua descriptor file trong Downloads (IPSW và ISO) và trên ổ APFS gắn vào, mỗi lần dưới 30 giây, log TCC không có request nào của osmatesd hay worker. Bản trước clone bằng `fclonefileat` thì macOS hỏi quyền Downloads cho app và osmatesd đứng chờ.
  - Còn lại: `make uitest` cho `CreatorUITests` và `InstallUITests` (cùng chặn như UI-01). Chưa kiểm: macOS từ Apple và từ IPSW (không có IPSW trong Downloads; máy còn khoảng 27 GiB, cần 60 GB trở lên cho IPSW 18 GiB và bản cài 24 GiB), `IntegrationTests.MacOS`, Windows từ ISO trong Downloads qua app. Đo dung lượng cài thật của Windows và macOS cho template trong lần cài đó.
- [ ] **UI-03** (P0, XL) Cửa sổ VM:
  - Toolbar start/stop/pause/snapshot/Keys/clipboard; full screen ẩn menu bar và che notch.
  - Đổi cỡ thì đổi độ phân giải; bắt và nhả bàn phím (con trỏ đã vào guest từ WG-02, [ADR-0043](adr/0043-shared-folders.md)); tiêu đề và icon Dock riêng mỗi VM.
  - Cửa sổ Windows đã có toolbar với menu Clipboard và Edit > Paste ([ADR-0045](adr/0045-clipboard.md)); khi bắt bàn phím phải để ⌘V cho menu lúc setting mang sang guest, và Win+V của hồ sơ PC vào menu Keys.
  - Xong khi: plan UnitTests và `make uitest` (`VirtualizationWindowUITests`, `EngineWindowUITests`) pass; bằng tay trên windev và macdev: bắt và nhả bàn phím, ⌘Q vào guest, ⌘V dán clipboard của Mac, Send Keys, full screen không đổi cỡ khi bắt hay nhả, kéo cửa sổ đổi độ phân giải, pause rồi resume với đồng hồ guest lệch dưới 2 giây, snapshot lúc pause, Shut Down rồi Start trong cùng khung cửa sổ.
  - Đã làm ([ADR-0048](adr/0048-the-machine-window.md)): mọi phím vào guest khi màn hình của cửa sổ giữ focus, kể cả ⌘Q và ⌘W; `KeyRouter` giữ Command tới sự kiện kế tiếp với guest Windows và Linux, nên ⌘V vẫn là Edit > Paste khi clipboard mang sang guest và ⌘Tab, ⌘Space không để lại phím Windows lẻ; Control-Option nhả (bỏ qua khi VoiceOver chạy), guest nhận Option nhả sau Control nên Windows không hiện key tip của menu, thông báo "Press ⌃⌥" lúc bắt; menu bar đủ app, File, Edit, View, Machine, Window, Dock menu; toolbar tùy biến theo từng hệ điều hành; Send Keys theo hệ điều hành; cú click kích hoạt cửa sổ chỉ kích hoạt; engine nhận phím qua `FramebufferView` và bảng `MacKeyCodes`, descriptor bàn phím tới `0x73` (WG-04: chỉ qua `KeyRouter`, descriptor tới `0xFF`); resize trên cả hai engine, chỉ khi người dùng đổi cỡ, không hỏi lúc mở cửa sổ, cửa sổ VZ mở đúng cỡ màn hình máy ảo khi màn hình Mac đủ chỗ vì screenshot chụp từ cửa sổ, VZ qua `reconfigure` và `displayDidEndReconfiguration`, máy macOS theo màn hình Retina; máy macOS mới mặc định 2880x1800 scale 2 (160 ppi), nét trên màn hình Retina ngay khi mở, trình tạo có thêm 1920x1200 scale 1 và màn hình chính theo scale của nó; full screen ẩn toolbar cả phiên, menu bar và Dock ẩn khi bắt, hiện ở mép khi nhả; pause của người dùng là lý do thứ hai của trạng thái paused (`vm pause`, `vm resume`, cửa sổ, Dock menu), snapshot lúc pause bỏ flush và ghi crash-consistent; Shut Down chỉ hỏi guest, trên engine bằng nút nguồn và không gửi `power/off` của FX-18 vì nó đóng app không hỏi lưu (Windows đã tắt màn hình thì lần bấm đầu chỉ bật màn hình), máy vẫn chạy với "Shutting Down" tới 2 phút, Force Stop hỏi trước; `vm stop` máy người dùng pause thì resume trước rồi hỏi agent như máy đang chạy, kể cả pause đang làm dở, còn pause và resume sau khi stop bắt đầu bị từ chối; máy host giữ vì đầy đĩa, hay pause không resume được, vẫn tắt ngay; snapshot giữ lượt quá 30 giây thì máy tắt với lý do đang snapshot; stop chỉ hỏi guest khi `canRequestStop` cho phép, vì máy VZ vẫn tính là chạy lúc restore, pause hay lưu snapshot; cửa sổ ở lại với Start sau stop từ cửa sổ hay từ guest, giao cho worker mới cùng khung; stop qua osmatesd đóng cửa sổ như cũ.
  - Đã kiểm bằng CLI trên máy này: console Linux của test guest trên VZ nhận `reconfigure` sang 1280x800 trong 0,8 giây nhưng giữ framebuffer 1024x768, view hiện nó có viền và con trỏ vẫn đúng pixel; windev pause 30 giây rồi resume lệch giờ dưới 0,2 giây, snapshot lúc pause 0,08 giây và crash-consistent; Windows tự shut down thì cửa sổ ở lại với Start, `vm start` từ CLI đóng nó và cửa sổ mới mở cùng khung; `vm stop` đóng cửa sổ. Ngày 2026-10-13: `vm key cmd+q` trên test guest ra KEY_LEFTMETA 1 trước KEY_Q 1 (canary trong `IntegrationTests.DisplayControl`); trên windev với Notepad, Control xuống, Alt xuống, Alt lên, Control lên hiện key tip của menu, còn nhả Control trước thì không; máy Debian 13 của thư viện trên VZ tự poweroff thì cửa sổ ở lại, worker 52 MB và process VM của framework (464 MB) thoát; cả suite `DisplayControl` pass trên bản cuối.
  - Còn lại: chạy `make uitest` (cần Automation Mode, không máy khác chạy); bước tay của chủ dự án, trong đó `vm resize` một máy Debian của thư viện trên VZ (console Linux giữ mode mới thấy trên test guest) và ⌘Space trên windev; `IntegrationTests.DisplayControl`, `HypervisorEngine`, `Snapshots` và bước pause của `Windows` từ ISO ở Integrate, trong đó `vm pause` rồi `vm stop` trên guest thật ở cuối `HypervisorEngine.pausesAndResumes` và `Snapshots.snapshotsAPausedMachine` (chưa chạy); mode macOS chọn ở 160 ppi và cho cấu hình Retina, và tắt một máy macOS từ cửa sổ của nó rồi clone hai lần và start cả hai clone (cửa sổ ở lại không giữ máy VZ; máy này không còn macdev); full screen trên MacBook có notch.
  - Bỏ so với thiết kế: `EngineInputTests` (Ubuntu trên engine), test giao quyền của `StopPolicy` và `CaptureStateTests.ignoresTheActivatingClick`. Thay bằng `FramebufferKeyTests`, `MachineWindowModelTests`, UI test (`testIgnoresTheActivatingClick`, `testForceStopsAndStartsAgainInTheSameFrame`) và bước tay trên windev: ⌘ lẻ mở Start, ⌘R mở Run, hướng cuộn, Shift nhả khi cửa sổ mất focus. Đường giữ và nhả Command của engine chưa có test end to end.
- [ ] **UI-04** (P0, M) Snapshot: danh sách có ảnh, tạo, revert, xóa, snapshot tự động, "Hoàn tác phiên agent".
- [ ] **UI-05** (P0, M) Cài đặt theo máy: CPU, RAM, màn hình, mạng, share, clipboard, quyền agent; resize đĩa khi có ST-01; USB khi có WE-16 và NW-07.
- [ ] **UI-06** (P1, L) Mục Agents:
  - Client đã đăng ký, cài một chạm, scope theo VM.
  - Dấu hiệu "agent đang lái", sheet duyệt, xem audit log và bản ghi phiên.
- [ ] **UI-07** (P1, M) Onboarding:
  - Nói rõ yêu cầu macOS 27.
  - Đăng ký daemon; VM đầu tiên trong một cú click.
- [ ] **UI-08** (P1, S) Menu bar extra: VM đang chạy, thao tác nhanh.
- [ ] **UI-09** (P1, S) Thông báo: cài xong, agent xin duyệt, đĩa sắp đầy, guest treo.
- [ ] **UI-10** (P1, M) "Thu thập chẩn đoán": log, panic report, phiên bản; không screenshot, kể cả `thumbnail.png` trong bundle (ADR-0047).
  - Cùng gói qua `osmates diagnostics [<máy>]`; không có tool MCP.
  - Xong khi: nút trong app và `osmates diagnostics` tạo cùng một gói có log, panic report và phiên bản, không có ảnh nào; `tools/list` không có tool chẩn đoán.
- [ ] **UI-11** (P1, S) Cmd-Q hỏi trước khi dừng VM đang chạy; tùy chọn suspend khi thoát.
  - Quit của worker chưa có phím tắt và vẫn shut down như cũ (ADR-0048); UI-11 thêm câu hỏi rồi mới gắn ⌘Q khi đã nhả bàn phím.
- [ ] **UI-12** (P1, M) Lỗi có hướng xử lý: giới hạn 2 macOS VM (xếp hàng), thiếu đĩa, ISO sai, `vmnet` lỗi sau nâng cấp macOS.
- [ ] **WG-13** (P1, S) Spike một app Windows trong cửa sổ Mac riêng, bước đầu của HZ-02:
  - Agent gửi danh sách và khung cửa sổ của một app; host hiện app đó trong một cửa sổ Mac riêng, input của cửa sổ đó vào guest.
  - Làm sau UI-03.
  - Xong khi: báo cáo spike: Notepad chạy trong cửa sổ Mac riêng, gõ và click tới đúng nó, độ trễ từ input tới khung mới được đo, cả lúc kéo cửa sổ và lúc thu nhỏ rồi mở lại (không màn đen); so hai cách: cắt framebuffer theo khung agent gửi, và nền một màu trong suốt sau taskbar; quyết định làm HZ-02 hay không.
- [ ] **UI-14** (P2, S) Kéo ISO/IPSW vào app để tạo máy.
- [ ] **UI-15** (P2, M) VoiceOver, điều hướng bằng bàn phím, String Catalogs (vi, en trước; rồi zh, ja, de, fr, es).
- [ ] **UI-16** (P2, M) App Intents và Shortcuts: start, stop, snapshot.

### M4. An toàn cho agent

- [ ] **SF-01** (P0, L) Quyền theo VM, mặc định tắt:
  - Scope `observe`, `input`, `exec_user`, `exec_admin`, `guest_files`, `host_transfer`, `snapshots`, `lifecycle`, `network`.
  - Cấp theo client: client có chữ ký được "luôn", còn lại 24 giờ.
  - Cùng DV-06, mục nào merge sau làm hai phần ADR-0056 để lại ([ADR-0056](adr/0056-ssh.md)): `sshEndpoint` vào `DaemonRequest.allowedRoles` cho app và CLI, từ chối trong session của agent; `SSHHostNames.names(for:taken:reserved:)` không cho tên trần với máy có `creator` khác nil (app và `osmates ssh-config` hiện tên theo listing, không đổi gì).
  - Xong khi: client mới qua MCP không làm được gì với máy nào; cấp quyền từ sheet hay `osmates agents allow` thì nó làm được; thu hồi thì nó dừng ở lời gọi kế tiếp; phiên read-only bị osmatesd từ chối kể cả khi request vượt bộ lọc của MCP.
- [ ] **SF-02** (P0, M) Duyệt ở host bằng sheet native cho thao tác phá hủy và vượt ranh giới host.
  - Cấp share cho agent là một lần duyệt; tới lúc đó agent có shell vẫn dùng được `osmates vm set --share` ([ADR-0043](adr/0043-shared-folders.md)).
  - Thêm elicitation ở client có hỗ trợ; không tool nào đặt `_meta["anthropic/requiresUserInteraction"]`.
- [ ] **SF-03** (P0, M) Lease:
  - `control_acquire` và `control_release`, mỗi VM một người lái, có hạn.
  - Người dùng chạm vào thì agent dừng; có dấu hiệu trên màn hình.
  - Dấu hiệu lease nói rõ gập máy hay pin yếu vẫn làm Mac ngủ giữa lượt của agent.
  - Làm trước SF-05 và SF-06, vì UI-13 cần lease.
  - Xong khi: thay đổi của phiên thứ hai bị từ chối, nêu phiên đang giữ; click của người trong cửa sổ làm agent dừng trước input kế tiếp; cửa sổ hiện lease, cả ở full screen; dấu hiệu lease ghi rõ gập máy vẫn làm Mac ngủ.
- [ ] **UI-13** (P0, L) Xem trực tiếp VM của agent và giành quyền: người dùng chạm vào thì lease của agent tạm dừng (SF-03).
  - Khi agent lái, cửa sổ vẽ con trỏ và điểm đích của agent và đưa con trỏ tới đó trước mỗi click, cạnh dấu hiệu lease của SF-03.
  - Con trỏ và dấu hiệu của agent mang tên client lấy từ chữ ký (SF-01).
  - Input của chính agent, kể cả các lệnh MCP chạy song song, không bao giờ tính là của người.
  - Phím bổ trợ hay phím IME còn giữ không làm agent dừng mãi.
  - Người đang giữ quyền thì clone dùng-một-lần của phiên agent không bị xóa khi agent xong, tới khi người trả quyền hay đóng cửa sổ.
  - Làm ngay sau SF-03; tên client cần SF-01 xong trước.
  - Xong khi: UI test trên cả hai engine (test guest Linux trên Virtualization.framework, firmware trên engine) qua một phiên `osmates mcp` thật: agent click thì con trỏ của agent, kèm tên client, tới điểm đích trước khi nút xuống (log của cửa sổ và của input, khung của phần tử `agent.pointer`); một click của người, kể cả từ app khác, làm agent dừng trong 1 giây, phím agent giữ được nhả, lệnh kế của agent nhận lỗi pause; hai lệnh input MCP chạy song song không làm agent dừng; người trả quyền khi còn giữ phím bổ trợ hay phím IME thì agent chạy tiếp; clone dùng-một-lần còn sau khi agent xong lúc người giữ quyền, và bị xóa khi người trả quyền; screenshot cho agent không có lớp phủ và chuyển động của con trỏ không thêm frame; di chuột khi agent lái không tới guest; Resume Agent trả quyền; thư viện hiện agent và Take Control của thư viện dừng nó. Trên một clone Windows với Notepad: như trên.
- [ ] **SF-04** (P0, S) Snapshot tự động khi lease bắt đầu; "Hoàn tác phiên agent".
- [ ] **SF-05** (P0, XL) Egress allowlist:
  - VM nối qua attachment file-handle tới proxy chính sách: domain, CIDR, cổng, kiểm DNS, chống DNS rebinding, log JSONL.
  - Preset: registry gói, GitHub, API model; chế độ chặn hết.
  - Đổi chính sách khi đang chạy.
- [ ] **SF-06** (P0, L) Proxy credential:
  - Guest chỉ có placeholder; proxy thay giá trị thật từ Keychain cho host trong allowlist, lọc phản hồi.
  - Giá trị thật không bao giờ vào guest hay kết quả MCP.
- [ ] **SF-07** (P1, M) Audit log append-only ở host: JSONL có chuỗi hash, ghi tool call, exec, input, chuyển file, mạng, lifecycle.
  - Xong khi: log của một máy còn đọc được sau `vm delete` và sau khi clone dùng-một-lần tự xóa; guest và agent qua MCP không xóa hay sửa được nó; sửa hay xóa một dòng trong file thì kiểm chuỗi hash báo đúng dòng đó.
- [ ] **SF-08** (P1, L) Ghi lại phiên:
  - Screenshot mỗi bước, asciicast cho exec, log egress, video HEVC tùy chọn.
  - Giữ 14 ngày; xuất trajectory.
- [ ] **SF-09** (P0, S) Preset "agent sandbox":
  - Clone dùng-một-lần, không share, không clipboard, egress allowlist.
  - Tắt khóa màn hình trong guest. Màn hình VM không khóa theo host, khác với agent chạy trên desktop host.
  - Làm sau SF-05.
  - Xong khi: máy tạo bằng preset là clone dùng-một-lần không share, không clipboard, egress chỉ theo allowlist; guest không khóa màn hình sau 30 phút rảnh.
- [ ] **SF-10** (P1, M) Threat model và fuzz mọi parser hướng guest: giao thức agent, virtqueue, TRB của xHCI, NVMe, descriptor USB, qcow2, OpenPGP (`cargo fuzz` cho agent).
- [ ] **SF-11** (P1, S) Dữ liệu từ guest luôn là không tin cậy: mô tả tool tĩnh; giới hạn kích thước; đánh dấu chuỗi từ guest trong kết quả.
- [ ] **SF-12** (P0, S) Guest không với tới dịch vụ chỉ nghe trên loopback của Mac (`127.0.0.1`, `::1`) ở mọi chế độ mạng, kể cả open.
  - Dịch vụ nghe mọi địa chỉ của Mac chỉ với tới ở chế độ open hoặc khi có rule `host` (SF-05).
  - Làm cùng bộ lọc trong worker của SF-05.
  - Xong khi: integration test trên cả hai engine, một dịch vụ cho mỗi loại địa chỉ, ở chế độ open, allowlist và blocked, đúng như trên; `vm info` nêu guest thấy gì của Mac.
- [ ] **AG-24** (P2, M) Agent chạy trong guest xin host snapshot, revert hay restart chính máy đó qua kênh guest agent.
  - Tắt mặc định, bật theo máy bằng scope `snapshots` của SF-01; sau revert, guest nhận thông báo đã về snapshot nào.
  - Làm sau SF-01 và UI-04.
  - Xong khi: trên cả ba OS, lệnh trong guest tạo snapshot, revert về nó, và chương trình sau revert đọc được thông báo; máy chưa bật thì lệnh bị từ chối kèm lý do.

### M5. Workflow dev và CI

- [ ] **DV-01** (P0, M) Port forward:
  - Rule vmnet của macOS 26/27 cho TCP và UDP, bind cả `127.0.0.1` và `::1`; tunnel qua agent khi đổi lúc chạy.
  - Có trên CLI và MCP.
  - Cổng của Mac dưới 1024 trên loopback bị từ chối kèm lý do: macOS chỉ cho root nghe ở đó.
  - Không bind địa chỉ khác của Mac để lách.
  - Xong khi: rule TCP và UDP từ `127.0.0.1` và `::1` của Mac tới guest chạy trên cả hai engine, thêm và bỏ được lúc máy chạy, qua CLI và MCP; cổng dưới 1024 bị từ chối kèm lý do, và không socket nào của OSMates nghe trên địa chỉ khác loopback.
- [ ] **DV-02** (P0, L) Sync workspace:
  - Copy vào, lấy diff ra, hiểu git.
  - Share VirtioFS cho guest VZ có thao tác remount; test với workload git nặng. Tới lúc đó máy VZ (Linux, macOS) từ chối share ([ADR-0043](adr/0043-shared-folders.md)).
  - Agent phát lại sự kiện FSEvents của host vào guest cho đường dẫn đang theo dõi, vì share không có inotify.
  - Preset "agent sandbox" (SF-09) lấy workspace ra dạng diff và báo cáo các file "return path" đã đổi (git hooks, `.mcp.json`, `CLAUDE.md`, CI).
  - Xong khi: workspace của máy tạo bằng preset "agent sandbox" ra dạng diff, và báo cáo liệt kê mọi file return path đã đổi.
- [ ] **DV-03** (P1, M) Runner CI:
  - GitHub Actions self-hosted và GitLab executor, mỗi job một VM dùng-một-lần: win-arm64, linux-arm64, macOS.
  - Có tài liệu.
- [ ] **DV-04** (P1, L) Template: image vàng là base DiskImageKit chỉ đọc, overlay ASIF theo VM, stack nông.
- [ ] **DV-05** (P1, M) Ma trận test: một script chạy trên clone của Windows, Ubuntu, Fedora, macOS N và N-1; báo cáo JUnit.
- [ ] **DV-06** (P0, M) `osmates ssh` và include vào `~/.ssh/config`; nút mở VS Code Remote-SSH ([ADR-0056](adr/0056-ssh.md)).
  - Mỗi máy một khóa ed25519 trong bundle, `ssh-keygen` tạo; guest agent thêm vào `authorized_keys` của tài khoản ssh đăng nhập (Windows: `administrators_authorized_keys` với ACL của Microsoft). Clone có khóa và pin riêng; `vm delete` xóa khóa, pin và block `Host` ngay, không chờ `.trash` của FX-21.
  - Host key đọc qua agent ở lần nối đầu rồi ghim trong bundle với `HostKeyAlias`, `StrictHostKeyChecking yes`; guest không thay được; key đổi thì từ chối tới khi người dùng chạy `osmates ssh <máy> --renew-host-key`; không hỏi lần đầu, không đụng `~/.ssh/known_hosts`.
  - `ssh` nối qua `ProxyCommand` của `osmates` với `ProxyUseFdpass`: IPv4 từ agent trên subnet của Mac, tối đa 4 địa chỉ trong 15 giây, trao socket cho ssh rồi thoát; không daemon mới, không port forward; không với tới được thì báo lý do, DV-01 thêm tunnel qua agent.
  - `osmates ssh <máy>` chỉ đọc file của OSMates nên chỉ đưa khóa của máy; `osmates ssh-config install` thêm một `Include` có đánh dấu ở đầu `~/.ssh/config` (xem diff, có backup); `uninstall` hay công tắc trong Settings gỡ đúng phần đó. Agent forwarding tắt, chỉ publickey.
  - Tên: luôn có `<máy>.osmates`; `<máy>` trần trừ khi cấu hình ssh của người dùng đã khớp tên đó, là `localhost` hay tên Mac, hoặc (sau SF-01) agent tạo máy.
  - macOS cần Remote Login và agent (MG-01); Windows cần OpenSSH Server, OSMates không cài (first logon chưa có mạng), lỗi đưa đúng lệnh của Microsoft kèm `Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any`: rule Windows tạo chỉ phủ profile Private, còn mạng của OSMates bị xếp Public; guest Windows không trả lời thì lỗi đưa riêng lệnh đó.
  - Xong khi: `osmates ssh <máy>` mở shell trên máy Linux từ cloud image tạo không có `--ssh-key` và trên máy macOS bật Remote Login; sau khi thêm include, `ssh <máy>` chạy không cần tham số, và host key khác key đã ghim thì ssh từ chối; `uninstall` trả `~/.ssh/config` về đúng từng byte; nút trong app mở VS Code Remote-SSH vào thư mục home trong máy.
  - Còn lại: `IntegrationTests.MacOS` (Remote Login) ở bước Integrate; bước `ssh` của `IntegrationTests.Windows.checksWindows` từ ISO, trên clone của base và hai lần trên clone giữ lại (trên clone Windows 11 24H2 đã chạy: mã thoát 3 và 4, lệnh một dòng, `icacls`, một dòng khóa, rule về Any); các kiểm sau `vm delete` của `IntegrationTests.CloudImages.createsBootsAndDeletesAMachine` (không bundle nào trong `.trash` còn `ssh/`, `ssh-config` không còn tên máy, `osmates ssh` lỗi); chủ dự án kiểm: `LibraryUITests` (`testHeadlessMachineOffersSSH`, `testOpenInTerminalReachesTheMachine`, `testPassesTheAccessibilityAudit`), `osmates ssh-config install --dry-run`, `install`, `ssh <máy> uname -a` và `uninstall` trên `~/.ssh/config` thật với `shasum -a 256` trước và sau, Set Up… và công tắc ssh by Name với file đó, Open in Terminal, Open in VS Code, và lời nhắc Local Network.
- [ ] **DV-07** (P1, L) SDK Python mỏng.
  - Viết provider OSWorld (5 hàm) và environment Harbor.
  - Trong đó có provider macOS cục bộ với snapshot RAM, thứ benchmark macOS hiện chưa có.
  - Một lõi driver cho class computer toolset của Anthropic SDK (Python và TypeScript) và `ComputerToolset` của OpenAI SDK (openai-python 3.31.0, openai-node 7.33.0): mỗi phương thức gọi input và screenshot của OSMates.
  - `confirm` của Anthropic SDK và `beforeAction` của OpenAI SDK nối với duyệt của SF-02.
  - Provider macOS cho benchmark: quyền Accessibility cấp sẵn trong template (MG-04), kích thước màn hình đặt chính xác, SIP giữ nguyên.
  - Provider macOS làm sau MG-04.
  - Xong khi: ví dụ của SDK chạy hết một tác vụ trên Windows, macOS và Linux qua driver; ví dụ trên máy Windows chạy hết một tác vụ qua cả hai SDK; một tác vụ OSWorld và một tác vụ Harbor chạy trên clone; provider macOS chạy một tác vụ với SIP bật.
- [ ] **DV-08** (P2, M) Vagrant provider.
- [ ] **AG-25** (P2, M) Plugin `terminal.backend` cho Hermes Agent: mỗi tác vụ chạy lệnh trong một clone dùng-một-lần (AG-04, AG-05), xóa khi tác vụ xong.
  - Giữ nguyên lời nhắc lệnh nguy hiểm của Hermes.
  - Làm sau AG-22.
  - Xong khi: một tác vụ Hermes ở chế độ không tương tác chạy lệnh trong clone của một máy Linux và một máy macOS, clone biến mất khi xong kể cả khi lỗi; lệnh nguy hiểm vẫn hỏi như backend mặc định.
- [ ] **DV-09** (P2, S) API ổn định có phiên bản: schema JSON của CLI và schema tool MCP, đăng trên website.
- [ ] **DV-12** (P1, S) Tự bật máy khi đăng nhập Mac, theo máy, tắt mặc định: start, hay resume nếu đã suspend, không mở cửa sổ, kể cả sau khi Mac khởi động lại.
  - Máy không bật tùy chọn giữ cách hiện nay (WE-03).
  - Tùy chọn ghi rõ: FileVault giữ Mac ở màn hình đăng nhập sau khi mất điện, nên máy chỉ chạy sau khi có người đăng nhập.
  - Làm sau DV-11 và phần suspend của WE-03.
  - Xong khi: integration test khởi động lại `osmatesd` như lúc đăng nhập: máy bật tùy chọn chạy trong 60 giây và trả lời `vm exec`, máy không bật vẫn dừng; `vm info` và thư viện hiện tùy chọn; máy đã suspend được resume chứ không boot lại.
- [ ] **DV-10** (P3, M) Đẩy và kéo image qua registry OCI.
- [ ] **DV-11** (P1, S) Chạy không người trông: start, resume máy đã suspend, `vm sign-in`, input, screenshot và exec khi màn hình Mac khóa và khi máy không có cửa sổ.
  - Làm sau WE-03, UI-03 và AG-17; trước DV-03.
  - Xong khi: integration test chạy các bước đó trên một máy Linux, một macOS, một Windows lúc màn hình Mac khóa; bước nào nền tảng không cho thì lệnh trả lỗi nêu lý do trong 30 giây, không treo.

### M6. Linux và macOS sâu hơn

Linux:

- [ ] **LX-01** (P0, M) Image tùy ý: cloud image arm64 bất kỳ, qcow2, raw hoặc ASIF, kèm user-data.
- [ ] **LX-02** (P1, L) Cài từ ISO có autoinstall, kickstart hoặc preseed:
  - Ubuntu Desktop, Fedora Workstation, Kali, Pop!_OS, CentOS Stream, Debian, Arch, openSUSE.
  - Chế độ "ISO bất kỳ" cài tay.
- [ ] **LX-03** (P1, M) Desktop image cho computer use: Xfce/X11 có bật a11y bus; GNOME và KDE Wayland nằm trong test resize và clipboard.
  - `process/start` `desktop` thay câu trả lời `-32007` bằng chạy trong phiên người dùng ([ADR-0041](adr/0041-programs-on-the-users-desktop.md)).
- [ ] **LX-04** (P1, M) Clipboard qua agent cho X11 và Wayland (`ext-data-control`), không cần SPICE.
  - Agent trả lời `clipboard/watch`, `read`, `write`, `set` của [ADR-0045](adr/0045-clipboard.md) và cho phép setting khác off; phía host giữ nguyên.
- [ ] **LX-05** (P1, S) A11y tree qua AT-SPI.
  - Agent trả lời `accessibility/tree` và `accessibility/act` của [ADR-0058](adr/0058-windows-accessibility-tree.md) thay câu trả lời `-32007`.
- [ ] **LX-06** (P1, S) Rosetta tùy chọn theo VM, dò `availability` lúc start; không xây tính năng phụ thuộc x86_64 Linux.
  - Rosetta vắng (macOS 27.0 không tự cài lại sau nâng cấp) thì máy vẫn start không có Rosetta và báo lệnh cài lại; kiểm lại trên beta macOS 28 (HZ-13).
  - Xong khi: trên Mac chưa cài Rosetta, máy bật Rosetta vẫn start, `vm info` và sự kiện nêu Rosetta vắng kèm lệnh `softwareupdate --install-rosetta`; cài xong thì lần start sau có Rosetta.
- [ ] **LX-07** (P1, S) Secure Boot cho Linux trên VZ (API của 27) với distro có shim ký.
- [ ] **LX-08** (P1, S) Âm thanh mặc định cho Linux desktop. Chế độ cache/sync của đĩa nằm ở ST-03.
  - Xong khi: Ubuntu Desktop và Fedora Workstation trên VZ phát và thu âm thanh ngay sau khi tạo, không cần cấu hình thêm.
- [ ] **LX-09** (P2, M) DNS forwarder trong agent qua vsock (ADR-0015).
- [ ] **LX-10** (P1, S) Image server headless nói rõ là headless; hiện IP và lệnh SSH; mở terminal của người dùng qua `osmates ssh` (DV-06).
  - Nhãn Headless ở hàng của máy và trong trình tạo; mục SSH trong chi tiết máy: địa chỉ, lệnh có nút Copy, Open in Terminal, Open in VS Code; toolbar của máy headless có Open in Terminal thay Show Window; Return hay double-click cũng mở terminal.
  - Open in Terminal mở một file `.command` tự xóa chạy `osmates ssh <máy>` bằng app mặc định của file `.command`; không cần include, không AppleScript.
  - Xong khi: máy Linux headless trong thư viện ghi rõ headless và hiện IP cùng lệnh SSH; một click mở terminal mặc định của Mac với `osmates ssh <máy>`, không hỏi host key.
  - Còn lại: như DV-06; Open in Terminal và Return hay double-click trên máy headless là phần chủ dự án kiểm bằng tay.
- [ ] **LX-11** (P2, L) Chọn engine theo máy cho Linux: Virtualization.framework (mặc định) hoặc engine riêng, chọn lúc tạo; `vm info` nêu engine và cái máy có hay mất.
  - Engine riêng có pin (WE-10), năm nút chuột, USB passthrough (WE-16); mất Rosetta, mất snapshot RAM tới WE-03 và âm thanh tới WE-07.
  - Agent Linux trên engine qua virtio-vsock (driver inbox của Linux, agent giữ một transport cho cả hai engine) hoặc qua cổng serial USB như Windows; ADR chọn.
  - Xong khi: Debian 13, Ubuntu 26.04, Fedora 44 từ cloud image tạo được trên engine qua CLI, MCP và app; bộ kiểm agent Linux (exec 1 GiB, file, snapshot, clone, `osmates run`) pass trên cả hai engine; máy trên engine thấy pin của Mac.
- [ ] **LX-12** (P1, S) Ngôn ngữ, múi giờ và layout bàn phím của máy Linux đặt lúc tạo qua cloud-init, mặc định theo Mac (lấy layout như WG-05); `vm_info` báo layout đang dùng.
  - Làm sau LX-04.
  - Xong khi: Debian, Ubuntu, Fedora tạo với ngôn ngữ, layout và múi giờ khác US có `localectl` và `timedatectl` khớp; `vm type` với layout không phải US thì dán (LX-04) hoặc từ chối nêu lý do, không gõ sai im lặng.

macOS:

- [ ] **MG-01** (P0, M) Cài agent tự động:
  - Provisioning bật Remote Login cho một khóa sinh riêng; daemon cài `.pkg` qua SSH rồi tắt lại.
  - Không còn bước cài tay (ADR-0019).
  - Xong khi: máy macOS mới từ IPSW có agent trả lời trước khi `vm create` xong, không bước tay nào; sau đó Remote Login tắt; `IntegrationTests.MacOS` không còn bước cài agent tay.
- [ ] **MG-02** (P1, M) Danh mục phiên bản: IPSW N, N-1, N-2 và beta; tải tiếp được, có kiểm; một cache dùng chung, đặt được vị trí.
- [ ] **MG-03** (P1, M) Clipboard và kéo thả qua helper app trong phiên người dùng.
  - `clipboard/watch`, `read`, và `set` có ảnh hay file thay câu trả lời `-32007` ([ADR-0045](adr/0045-clipboard.md)); cho phép setting khác off.
  - Gỡ quarantine khỏi gói.
  - `process/start` `desktop` (và `architecture` nếu muốn) thay câu trả lời `-32007` ([ADR-0041](adr/0041-programs-on-the-users-desktop.md)).
  - Mỗi VM một kênh.
  - Dùng lại helper app của MG-04; làm sau MG-04.
- [ ] **MG-04** (P0, L) A11y tree qua AX: helper được cấp Accessibility một lần trong template.
  - Helper đó là app theo user trong phiên người dùng (ADR-0019, ADR-0041); MG-04 làm nó, MG-03 dùng lại.
  - Agent trả lời `accessibility/tree` và `accessibility/act` của [ADR-0058](adr/0058-windows-accessibility-tree.md) thay câu trả lời `-32007`.
  - Xong khi: trên máy macOS 27, `vm elements` và `screen_elements` đọc cây của Finder và System Settings, ref và khung theo tọa độ screenshot; `set_value` vào ô tìm kiếm của System Settings thì cây đọc lại đúng giá trị; `invoke` một mục của sidebar chọn mục đó; ref của cửa sổ đã đóng bị từ chối là cũ; clone của máy đã cấp quyền không hỏi lại quyền Accessibility.
- [ ] **MG-05** (P1, S) Giới hạn 2 macOS VM: nhả đối tượng VZ ngay khi dừng; xếp hàng cho agent; giải thích trong UI.
- [ ] **MG-06** (P1, S) Hardware model lấy từ restore image để iCloud dùng được.
  - Kiểm `VZMacHardwareModel.isSupported` trước khi start.
  - Cảnh báo khi clone hoặc di chuyển.
- [ ] **MG-07** (P1, S) Snapshot tự động trước khi nâng cấp OS trong guest; đường lui là nâng cấp từ IPSW.
- [ ] **MG-08** (P1, S) Kiểm tên người dùng khác tên trên host (provisioning hỏng khi trùng).
- [ ] **MG-09** (P2, S) Trước tháng 6 năm 2027: kiểm device support của host so với IPSW beta mới, giải thích khi thiếu.
- [ ] **MG-10** (P2, S) Clone máy macOS: mặc định identifier mới (AG-04); tùy chọn giữ machine identifier để UDID provisioning của Xcode không đổi, kèm cảnh báo không chạy hai bản cùng identifier một lúc.
  - Làm sau MG-06.
  - Xong khi: clone giữ identifier có cùng UDID với bản gốc, clone mặc định thì khác; app ký bằng provisioning profile chạy được trên clone giữ identifier.
- [ ] **MG-11** (P1, S) Ngôn ngữ, vùng, múi giờ và layout bàn phím của máy macOS đặt lúc tạo, ở lần provisioning đầu, mặc định theo Mac; `vm_info` báo layout; agent không cần quyền admin để có múi giờ đúng.
  - Làm sau MG-01.
  - Xong khi: máy macOS tạo với ngôn ngữ, layout và múi giờ khác Mac có `AppleLanguages`, `AppleLocale`, layout và múi giờ khớp, kiểm qua agent không admin.
- [ ] **MG-12** (P2, M) Template máy macOS cho việc iOS và macOS của agent: Xcode chép từ bản trên Mac (không đăng nhập Apple Account trong guest), first launch xong, phiên người dùng tự đăng nhập để `xcodebuild test` và Simulator chạy không người trông.
  - Làm sau MG-01, MG-03, DV-04, AG-05.
  - Xong khi: `osmates run` trên clone của template chạy `xcodebuild test` của một project mẫu có UI test trên Simulator, trả exit code và result bundle.
- [ ] **MG-13** (P1, S) Báo khi máy macOS mất RAM sau cập nhật: agent macOS báo `hw.memsize_usable` trong `session/state`.
  - Thấp hơn một nửa RAM cấu hình thì `vm info`, sự kiện và cửa sổ máy nêu RAM guest dùng được, rằng đây là lỗi của Apple sau khi cập nhật trong guest, và cách tránh: revert snapshot của MG-07 hay cài lại từ IPSW.
  - Không đọc hay sửa auxiliary storage.
  - Làm sau MG-07.
  - Xong khi: unit test với giá trị giả; máy macOS 27 thường không báo gì; một máy macOS 15.6.1 với 8 GiB RAM cài từ IPSW, cập nhật trong guest lên 15.8.1, thì `vm info` và sự kiện báo RAM dùng được dưới 4 GiB, hoặc ADR ghi bản cập nhật đó không còn tải được.

Chung:

- [ ] **ST-01** (P0, M) Resize đĩa cho cả ba OS: tăng image, agent nới phân vùng (`diskutil apfs resizeContainer`, `growpart`, `Resize-Partition`), kiểm dung lượng sau đó.
- [ ] **ST-02** (P1, M) Thư viện trên volume bất kỳ, có bookmark, trạng thái "volume offline"; di chuyển VM.
  - Thêm Show in Finder và kiểu package `com.osmates.machine` cho bundle, với luật cho bundle bị Finder nhân đôi (chuyển từ UI-01, ADR-0047); chọn volume trong form của trình tạo máy.
  - Kiểu package có document icon do hệ thống tạo: `UTTypeIcons` với `UTTypeIconBadgeName` là app icon `OSMates` và `UTTypeIconText` "Machine", như kiểu `com.apple.logarchive` của Console.
  - Xong khi: tạo, chạy, snapshot máy Windows, macOS, Linux trên ổ APFS ngoài; rút ổ khi máy tắt và khi máy chạy rồi cắm lại: máy hiện offline, không bao giờ tạo lại hay ghi đè đĩa.
- [ ] **ST-03** (P1, S) Chọn định dạng và chế độ cache/sync của đĩa theo OS. ASIF không trả dung lượng trong guest macOS, RAW thì có; đo trước khi chọn.
  - Xong khi: 20 lần force stop lúc guest đang ghi, máy macOS và Linux boot lại sạch, không mất cấu hình người dùng.
- [ ] **ST-04** (P1, S) Không khóa độc quyền đĩa của VM đang chạy chỉ để liệt kê.
- [ ] **ST-05** (P1, M) Import và export: VMDK, qcow2, RAW và bundle máy ảo của các app phổ biến trên Mac; xuất RAW và qcow2.
  - Làm sau WG-11; máy Windows dùng reader của WG-11.
  - Xong khi: máy Linux và Windows từ VMDK và qcow2, và máy macOS, Linux, Windows từ bundle của hai app phổ biến khác trên Mac, import rồi boot được; ảnh qcow2 xuất ra qua `qemu-img check`; ảnh RAW và qcow2 xuất ra import lại và boot được.
- [ ] **ST-06** (P1, S) Dung lượng rõ và gọn:
  - Thư viện, `vm list` và `vm_info` hiện dung lượng đã cấp và logic của mỗi máy và snapshot.
  - Bundle máy mặc định loại khỏi Time Machine; Settings có công tắc đưa lại vào backup.
  - Clone dùng-một-lần còn sót được dọn ở lần daemon khởi động sau.
  - Làm sau WE-06 và ST-02.
  - Xong khi: `tmutil isexcluded` báo loại trừ cho bundle mới và không loại trừ sau khi bật công tắc; số trong app lệch `du` dưới 1%; clone ephemeral sót lại sau khi kill daemon biến mất ở lần khởi động kế.
- [ ] **NW-01** (P1, S) Spike bridged không cần entitlement phải xin Apple:
  - Helper chạy root, đăng ký bằng `SMAppService.daemon`, mở vmnet ở chế độ bridged và chuyển frame cho worker qua file handle (`VZFileHandleNetworkDeviceAttachment` cho máy VZ, thẳng vào engine).
  - Người dùng chỉ duyệt helper trong System Settings.
  - Xong khi: báo cáo spike nêu API và trạng thái tài liệu của nó trên macOS 27, bước người dùng phải duyệt, throughput so với NAT, và quyết định làm hay bỏ bridged; nếu bỏ thì RL-12 nêu cách thay (host-only của NW-02 cộng port forward DV-01).
- [ ] **NW-02** (P1, M) Mạng host-only và VM với VM, IP tĩnh qua DHCP reservation.
  - Do app tự lưu, vì vmnet không lưu.
  - Kiểm lại lỗi subnet tùy chỉnh của spike S3 trên 27.x.
- [ ] **NW-04** (P1, S) Test cùng Tailscale, WireGuard và VPN công ty; ghi lại route.
  - Xong khi: với VPN full-tunnel trên Mac, guest VZ và guest engine ra internet, MTU đúng, DNS theo VPN; nếu NAT của macOS không NAT sang `utun` thì ghi known issue (RL-12) và mở item cho cách sửa không cần root.
- [ ] **NW-05** (P1, L) Bridged sau NW-01 nếu spike đạt; xử lý đổi interface và Wi-Fi.
  - Xong khi: máy VZ và máy engine ở chế độ bridged nhận IP từ DHCP của LAN và máy khác trên LAN mở được kết nối vào guest; đổi mạng Wi-Fi hay rút Ethernet thì guest có lại mạng trong 30 giây mà không restart.
- [ ] **NW-06** (P2, S) IPv6 cho NAT.
- [ ] **NW-07** (P1, M) USB passthrough cho guest VZ qua AccessoryAccess và `VZUSBPassthroughDevice`.
  - Liệt kê lớp thiết bị hỗ trợ; cảnh báo thiết bị isochronous; lỗi gắn thiết bị của framework thành thông báo nêu thiết bị và lý do, không phải mã lỗi trần.
  - Đầu đọc thẻ SD đi qua passthrough nếu là USB, không thì gắn block device của thẻ như ổ tháo rời.
  - Không có API để app xin thiết bị: cửa sổ máy và `vm usb` chỉ tới chỗ chọn trong menu Virtual Machine Accessories của macOS.
  - Thiết bị cùng loại hiện kèm serial.
  - Xong khi: một ổ USB và một khóa bảo mật USB gắn vào guest Linux và macOS qua CLI rồi tháo ra; webcam bị cảnh báo là isochronous trước khi gắn; một lần gắn bị framework từ chối hiện tên thiết bị và lý do; khi chưa có thiết bị nào được cấp, cửa sổ máy và `vm usb` nêu menu Virtual Machine Accessories; hai thiết bị cùng vendor và product hiện serial khác nhau.

### M7. Beta riêng

- [ ] **RL-01** (P0, M) Ký Developer ID và notarize trong CI; DMG đã staple; test cài trên Mac sạch, cả lần mở đầu với ngôn ngữ hệ thống Đức và Nhật.
  - Trên macOS 27 có báo cáo app crash ở lần mở đầu khi ngôn ngữ hệ thống không phải tiếng Anh: assertion của CoreUI khi AppKit vẽ symbol.
  - Xong khi: DMG của CI qua `spctl --assess --type open --context context:primary-signature` và `xcrun stapler validate`; trên Mac sạch, app mở lần đầu không bị Gatekeeper chặn và không crash với ngôn ngữ hệ thống Anh, Đức và Nhật.
- [ ] **RL-02** (P0, M) Sparkle 2 có EdDSA, kênh beta; cập nhật khi VM đang chạy: chờ hoặc suspend, `bootout`, thay bundle, đăng ký lại, resume.
- [ ] **RL-03** (P0, M) License và thanh toán:
  - MoR, file license ký Ed25519, ân hạn offline.
  - Không bao giờ chặn VM đang chạy; không tính năng nào bị khóa với người dùng free.
  - Trang giá nói trong một câu ai miễn phí (cá nhân dùng phi thương mại, tổ chức phi lợi nhuận, trường công hay phi lợi nhuận) và ai trả (công ty, người tự làm có thu nhập từ việc dùng OSMates, cơ quan nhà nước); giá năm mỗi user; hoàn tiền 30 ngày.
  - Không nhắc, badge hay đếm ngược trong app; email chỉ gửi file license lúc mua, gia hạn và đổi seat; hủy gia hạn một bước từ email đó; dùng không cần tài khoản.
  - Xong khi: mua, gia hạn và đổi seat qua MoR gửi file license qua email; file hết hạn không chặn máy nào và không khóa tính năng nào; app không có nhắc, badge hay đếm ngược về license; câu đầu trang giá nêu ai miễn phí; hủy gia hạn từ email cần một bước.
- [ ] **RL-04** (P0, L) Website `osmates.com`:
  - Landing, docs (CLI, MCP, guide).
  - Changelog, yêu cầu hệ thống, known issues (RL-12), privacy, terms, refund.
  - Kênh riêng: GitHub org `osmates`; chưa cần tài khoản X ở beta.
  - Câu đầu trang nói rõ: engine riêng trên Virtualization.framework và Hypervisor.framework, không QEMU.
  - Xong khi: site có landing, docs CLI và MCP, changelog, yêu cầu hệ thống, known issues, privacy, terms và refund; câu đầu trang nêu không QEMU; kiểm link trong CI không thấy link hỏng.
- [ ] **RL-05** (P0, S) Tracker công khai và nhịp phát hành; phản hồi trong ngày ở tuần đầu.
- [ ] **RL-06** (P0, M) Màn hình notice mã nguồn mở, SBOM SPDX mỗi bản; kèm license EDK2, libtpms, OpenSSL, virtio-win, Sparkle, `microsoft/secureboot_objects` (dbx của máy Windows, ADR-0051).
  - WinFsp: "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos" với link repo trong UI và tài liệu, mã nguồn 2.1 kèm mỗi bản (ngoại lệ FLOSS, [ADR-0043](adr/0043-shared-folders.md)).
- [x] **RL-07** (P0, S) ID thiết bị của OSMates, không đăng ký ID nào; bảng mọi ID ở [ADR-0057](adr/0057-device-ids.md):
  - Giữ ID code đang dùng, ghi là chưa đăng ký: USB trong dải thử nghiệm, PCI `1b36` (`0008`, `000d`, `0010`), INQUIRY `OSMates` của ổ DVD, EDID `OSM` (ADR-0030).
  - PCI subsystem `1af4:1101` Red Hat cấp cho OSMates (2026-10-15) trên mọi function.
  - Agent tìm cổng serial theo product string `OSMates` thay cho VID:PID (sửa ADR-0040), nên VID:PID ra khỏi bootstrap cố định và đổi được ở bản sau. Phải xong trước bản phát hành đầu.
  - Xong khi: tài liệu liệt kê mọi ID và trạng thái; test của agent tìm được cổng serial khi VID:PID đổi.
  - Kết quả: bảng ở ADR-0057; agent tìm cổng theo iProduct `OSMates Serial Port` (không phải `OSMates`), bước `device-ids` qua với `1209:000f`, agent trả lời sau 13 giây; máy Windows và Linux cài trước giữ mạng, ổ và mount.
- [ ] **RL-14** (P0, M) Public repo khi sản phẩm hoàn chỉnh và chạy tốt end to end: `SECURITY.md`, mẫu issue, quy tắc đóng góp kèm DCO, rà lịch sử không chứa secret.
  - Làm khi M2, M3 và M4 đã đạt tiêu chí "Xong khi" của mốc.
  - Làm cuối M7, sau các việc khác của M7, ngay trước DMG đầu.
  - Xong khi: community profile của repo public đủ README, LICENSE, CONTRIBUTING, CODE_OF_CONDUCT, mẫu issue và PR, GitHub nhận `SECURITY.md`; quét mọi ref không thấy secret; lịch sử public không còn email cá nhân; PR thiếu sign-off thì DCO fail.
- [ ] **RL-08** (P0, S) Agent Windows không ký:
  - `osmates-agent.exe` có VERSIONINFO; kiểm Smart App Control và Defender.
  - Docs và release notes nêu hậu quả và cách thêm exception, kể cả máy domain hay Intune.
  - windev (Windows 11 24H2) sau các lần agent tự cập nhật (ADR-0040): Defender không phát hiện gì, Smart App Control ở chế độ đánh giá. Khi Windows bật hẳn Smart App Control, bản agent chưa ký kế tiếp bị chặn, update chỉ được báo lỗi kèm lý do.
  - Bản cập nhật tích lũy của Windows ngày 2026-10-13 (KB5127648) có known issue không bật được Smart App Control.
  - Xong khi: `(Get-Item osmates-agent.exe).VersionInfo` có tên sản phẩm và phiên bản khớp bản build; điều xảy ra khi cài và cập nhật agent trên một clone bật hẳn Smart App Control được ghi vào docs, kèm build Windows đã dùng; release notes mỗi bản nêu agent chưa ký và trỏ tới cách thêm exception.
- [ ] **RL-09** (P1, S) Crash report và telemetry đều opt-in: MetricKit, CrashReportExtension.
- [ ] **RL-10** (P1, S) Cài CLI vào `PATH` từ app; Homebrew cask.
- [ ] **RL-12** (P0, S) Trang "chưa chạy được gì" và FAQ: có chạy trên Linux không, Windows có 3D không, có dùng QEMU không.
  - Ghi các giới hạn của Apple: App Store, Apple Account, serial, MDM không giao profile cho guest 27, giới hạn 2 máy macOS (MG-05).
  - Known issues cập nhật theo bản: guest macOS cập nhật trong máy lên 14.8.9, 15.8, 15.8.1 hay 26.7.x có thể treo màn hình đen, hoặc chỉ dùng được khoảng 1,75 GB RAM dù cấp bao nhiêu (lỗi của Apple, còn trên host 27.2 RC; tránh bằng snapshot trước khi cập nhật, MG-07, hay cài lại từ IPSW); iCloud Private Relay trong guest 27 lộ IP của Mac; VPN full-tunnel và NAT (NW-04); thiết bị USB isochronous không vào guest Virtualization.framework; guest Virtualization.framework không có pin; game có anti-cheat kernel không chạy trong máy ảo; agent Windows chưa ký (RL-08); đọc file trong share trên Windows đôi khi lỗi 'Error performing inpage operation' (lỗi `viofs` của virtio-win, issue 1659), nhiều hơn khi đọc song song và khi Mac bận, file trên Mac không bị ảnh hưởng: đọc lại là được, `vm copy` một file và `vm clipboard read --files` tự đọc lại, `vm copy` một thư mục vẫn có thể lỗi và copy lại là được; theo code, hiếm khi một lần đọc có thể ra sai byte mà không báo lỗi, chưa test nào thấy (FX-25).
  - Nhãn beta trong app (About, thư viện) và trên site.
  - Xong khi: trang known issues trên site và release notes mỗi bản liệt kê các mục trên, mục nào có cách tránh thì kèm cách tránh; About, cửa sổ thư viện và site hiện chữ beta.
- [ ] **RL-13** (P2, S) Thử build với Enhanced Security / MIE cho các process.
- [ ] **RL-16** (P1, S) Bản cập nhật không làm hỏng máy có sẵn:
  - Lần start đầu của mỗi máy sau khi engine, firmware hay agent của OSMates đổi, daemon chụp snapshot đĩa trước, giữ theo chính sách snapshot của UI-04.
  - Bản trước vẫn tải được.
  - Làm sau RL-02 và UI-04.
  - Xong khi: integration test cập nhật build N-1 lên N với một máy mỗi OS: mỗi máy có snapshot "trước N", boot được trên N, và revert về snapshot đó chạy được.

### M8. 1.0

- [ ] **QA-01** (P0, L) Mac mini tự host chạy hằng đêm: mọi integration suite, soak, benchmark, conformance MCP, contract test client.
- [ ] **QA-02** (P0, M) Chạy toàn bộ suite trên beta macOS từ tuần WWDC; mọi lệnh VZ chạy trên queue của VM.
- [ ] **QA-03** (P0, M) Soak 7 ngày: RSS theo VM có ngân sách, cảnh báo khi vượt.
- [ ] **QA-04** (P1, M) Stress host: đĩa gần đầy, thiếu RAM, nóng máy, ngủ/thức, gập máy, đổi màn hình ngoài.
- [ ] **QA-05** (P1, M) Công bố benchmark (boot, fio, iperf3, độ trễ screenshot, snapshot).
- [ ] **QA-06** (P1, M) UI test XCUITest cho các luồng chính; kiểm a11y của app.
  - Mở rộng target `OSMatesUITests`, `UITests.xctestplan` và `make uitest` mà UI-01 tạo (ADR-0047); UI-03 thêm `VirtualizationWindowUITests` và `EngineWindowUITests` cho cửa sổ máy (ADR-0048).
- [ ] **QA-07** (P1, S) Panic report của host vào bundle chẩn đoán; gửi FB cho Apple.
- [ ] **QA-08** (P0, M) Suite Windows chạy trên clone APFS của một bản cài sẵn: `IntegrationTests.Windows` cài Windows từ ISO ở mọi lần chạy (Setup 26 phút; cả suite 43 và 47 phút ở hai lần pass, 79 phút ở một lần hỏng lúc host bận), và 19 lần chạy lại sau khi sửa trong workflow của item đều là cài lại.
  - P0 dù nằm ở mục QA: là hạ tầng cho workflow của item, vì mọi item Windows về sau đều chạy lại suite.
  - Làm trước các item thêm bước vào suite Windows: WE-03, WE-06, WE-07, WE-08, WE-09, WE-15, WE-17, WE-21, WG-05, WG-06, WG-08, WG-09, WG-10, WG-12, UI-04, UI-05.
  - Làm ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md)):
    - Suite thành bảng 29 bước có tên (`WindowsSuitePlan.steps`, có cả `keyboard-layouts` của WG-04; FX-21 thêm 8 bước đĩa, thành 37; WG-08 thêm `elements`, thành 38; FX-23 thêm `keyboard-wake`, thành 39; DV-06 thêm `ssh` sau `network`, thành 40; RL-07 thêm `device-ids` sau `smbios`, thành 41; FX-25 thêm `shares-reads` sau `shares`, thành 42; FX-29 thêm `restart-loop` và `servicing-stop`, thành 44; FX-26 thêm `clock` sau `smbios`, thành 45; FX-35 thêm `typing` sau `keyboard-wake`, thành 46; FX-10 thêm `restarts` sau `stops`, thành 47). Chỉ bước `install` cần bản cài mới, và mỗi bước chạy riêng lẻ được và chạy lại được trên cùng máy.
    - Các bước restart Windows rồi đăng nhập lại (`stops`, `secure-boot`, `keyboard-layouts`, `snapshot-revert`) đăng nhập qua runner, thử tối đa 3 lần như `osmates run`; `shares` đọc 1 MiB một lần và đọc lại khi viofs báo lỗi in-page, tổng cộng tối đa 3 lần đọc, mỗi lỗi là known issue.
    - Runner tắt automatic update trên máy của lần chạy ngay khi agent trả lời lần đầu ("Configure Automatic Updates" tắt qua giá trị registry `NoAutoUpdate` Microsoft ghi trong tài liệu): Windows shutdown chờ việc update đã bắt đầu, có thể quá grace 30 giây (ADR-0049) mà `stops` và `power-button` đo với 28 giây, và lần start đầu của clone làm bù việc của những ngày từ lúc có base. Lần dừng quá 28 giây thì bước chờ worker tắt máy rồi chạy tiếp, không làm các bước sau thành not run. Bước `servicing-stop` của FX-29 cố ý stage một bản cập nhật tích lũy để kiểm lần dừng gặp việc cập nhật.
    - `make windows-base` cài một base từ ISO, giữ dừng và chưa từng start, tên `winbase-<fingerprint>`, có manifest trong bundle; nếu đã có base khớp thì chỉ báo tên.
    - `OSMATES_WINDOWS_BASE=<base>|auto` (cần `OSMATES_WINDOWS_ISO`) clone base bằng `vm clone` và chạy mọi bước còn lại.
    - Base bị từ chối, có nêu lý do, khi khác ISO, firmware, variable store Secure Boot, đĩa trả lời (answer file, driver, WinFsp, file Setup) hay mặc định máy; khi đã start, đã ghi, đã compact hay có snapshot; khi quá 30 ngày; hoặc khi một lần chạy đã thấy Windows liệt kê thiết bị khác.
    - windev không bao giờ là base.
    - `OSMATES_WINDOWS_STEPS` chạy một bước hay một khoảng; `OSMATES_WINDOWS_MACHINE` chạy các bước đó trên một clone của base và giữ máy lại.
    - `INTEGRATION_FILTER` chọn suite hay test cho mọi suite.
    - Logic chọn bước và base có unit test chạy trong `make test`.
    - Lần chạy cuối của mỗi thay đổi vẫn cài từ ISO.
  - Xong khi:
    - `make windows-base` cài base từ ISO 26300 một lần; lần gọi sau báo base khớp trong dưới 60 giây theo thời gian test tự in và không start máy nào.
    - `IntegrationTests.Windows` với `OSMATES_WINDOWS_BASE=auto` qua 28/29 bước trên clone. Output và attachment nói bước `install` bị bỏ qua và vì sao. Theo `windows-run-*.json`, clone cộng `first-desktop` ngắn hơn `install` cộng `first-desktop` của lần chạy từ ISO trên cùng tree ít nhất 20 phút.
    - Base khác ISO, firmware hay đĩa trả lời, base quá 30 ngày, windev làm base hay làm máy chạy bước: đều bị từ chối, có nêu lý do, trước khi máy nào start.
    - Danh sách thiết bị khác thì lần chạy dừng trước bước cần agent đầu tiên, in các dòng `+`/`-` và đánh dấu base cũ để `make windows-base` làm lại.
    - Trên một clone giữ lại: mọi bước trừ `install`, `first-desktop` và `keyboard-bugcheck` qua hai lần liền; một bước chạy trong vài phút; một khoảng bước chạy đúng thứ tự; tên bước sai bị từ chối; lỗi trong một bước ghi tên bước.
    - `keyboard-bugcheck` qua ở lần chạy base và lần chạy từ ISO. Trên clone giữ lại, phép kiểm của nó trượt 2/6 lần dù log worker cho thấy Windows bugcheck cả 6 lần: WER 1001 mất khỏi System log khi bugcheck ngay sau một lần boot. Từ FX-23 bước xét theo lần boot mới và Kernel-Power 41 của nó ([ADR-0059](adr/0059-usb-remote-wakeup.md)). Bước giữ nghiêm, không gửi lại phím.
    - `IntegrationTests.Windows` từ ISO trên tree cuối qua 29/29.
  - Kết quả (2026-10-15, cùng tree, bảng 28 bước trước khi có `keyboard-layouts`): base `winbase-409f8a5` chiếm 18,0 GB (16,8 GiB); `make windows-base` báo base khớp trong 7 giây, không start máy. Lần chạy từ ISO qua 28/28 trong 41 phút (`install` 22 phút 1 giây). Lần chạy base qua 27/28 trong 21 phút 34 giây; clone cộng `first-desktop` 159 giây, ngắn hơn 19,7 phút lúc host tải 26 đến 45, lần chạy base khác 78 giây, ngắn hơn 21,0 phút. Clone dùng 26,4 GB, 20,4 GB không chia sẻ với file nào. Trên clone giữ lại, lần thứ hai cần ba lần gọi: bước `stops` đăng nhập một lần, 17 giây sau khi khởi động lạnh, và mật khẩu không tới LogonUI (không có 4625; trường hợp của FX-14); `shares` gặp lỗi đọc viofs một lần. Sau khi rebase lên WG-04 (29 bước): `OSMATES_WINDOWS_BASE=auto` vẫn chọn `winbase-409f8a5`, cùng 26 thiết bị; trên clone giữ lại `stops`, `shares`, `keyboard-layouts`, `snapshot-revert` qua hai lần liền, lần thứ hai sign-in đầu sau khi revert bị mất và lần thử lại của runner qua. Sau đó hai lần chạy base hỏng ở `stops`: lần dừng đầu bị cắt ở grace 30 giây khi Windows Update trên clone đang tải bản cập nhật (SCM 7043), rồi `vm start` gặp máy còn đang dừng và 20 bước không chạy; trên hai clone mới của windev có `NoAutoUpdate`, Windows Update tìm thấy 0 bản cập nhật ở mọi lần scan và các lần dừng mất 3 đến 5 giây. Trên tree cuối, có `NoAutoUpdate` (2026-10-15 và 16): lần chạy từ ISO qua 29/29 trong 62 phút (`install` 36 phút 17 giây, host tải 5 đến 26, swap tới 17,8 GB); lần chạy base qua 28 bước, `install` bỏ qua, clone cộng `first-desktop` 86 giây lúc host tải 4 đến 5, ngắn hơn 35,5 phút so với lần chạy từ ISO đó và 20,9 phút so với lần chạy từ ISO ngày 2026-10-15; hai lần chạy base trước đó chỉ hỏng ngưỡng 60.000 IOPS của `disk` lúc host tải 10 đến 14. Trên clone giữ lại mọi bước trừ `install`, `first-desktop`, `keyboard-bugcheck` qua hai lần liền, mỗi lần một lần gọi. `keyboard-bugcheck` qua ở cả ba lần chạy base và lần chạy từ ISO. Mọi lần dừng có đo đều dưới 28 giây.

### M9. GPU

- [ ] **GP-01** (P1, XL) 3D cho Linux trên VZ: virtio GPU qua `VZCustomVirtioDevice` (macOS 27) với virglrenderer, Venus trên MoltenVK hoặc virgl trên ANGLE; canary glxinfo, vkcube, WebGL; fuzz giao thức.
- [ ] **GP-02** (P1, XL) Windows 3D sau 1.0, không tự ký driver kernel:
  - Đích là D3D12, để D3D9On12 có sẵn.
  - Chỉ dùng driver WDDM 3D đã có chữ ký Microsoft từ upstream, license tương thích MIT, ship nguyên bản như `viogpudo`; engine làm backend ở host.
  - WG-09 snapshot trước khi đổi driver; 2D là đường lui.
  - Tới khi có driver như vậy, 1.0 chạy 2D cộng WARP và nói rõ trong app và FAQ (RL-12).
  - Xong khi: ADR chọn driver và ghi lý do; D3D11 và D3D12 qua canary (dxdiag, một app CAD, một game DX12 không anti-cheat) trên windev; suspend và snapshot RAM vẫn chạy khi 3D bật.
- [ ] **GP-03** (P2, M) Đo và công bố Metal trong guest macOS 27 (GPU family, argument buffers). Không dùng shim trong guest.
- [ ] **GP-04** (P3, L) Giải mã video qua VideoToolbox cho guest Linux.

### Lỗi và nợ kỹ thuật đang biết

- [x] **FX-01** (P1, S) `vm type` đôi khi rơi ký tự với chuỗi dài: một lần `longTextArrivesWholeAndInOrder` mất 11 phím, là evtest của test guest tràn buffer 64 sự kiện của evdev ở nhịp 1 ms; sửa trong FX-35 ([ADR-0066](adr/0066-keys-at-a-measured-pace.md)), xong cùng FX-35.
- [x] **FX-02** (P1, S) `vm list` giữ mãi bản ghi của máy chạy từ spec file. Sau integration test còn `uefi-*` ở trạng thái `failed`: kiểm vì sao stop sau timeout lại thành `failed`.
  - FX-29 làm phần dừng cưỡng bức ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)): `vm stop --force`, `vm_stop` `force`, `powerOff` của worker, force-quit worker không trả lời rồi SIGKILL nếu nó còn chạy; fx-host dựa trên phần này, còn lại bản ghi của máy chạy từ spec file.
  - Kết quả ([ADR-0005](adr/0005-process-model.md), [ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md), [ADR-0035](adr/0035-frames-events-and-input.md), [ADR-0055](adr/0055-windows-suite-on-a-base-install.md), [ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)): stop sau timeout không thành `failed`; teardown của integration test chạy `vm stop` rồi `pkill` worker ngay, giữa grace 30 giây, nên supervisor ghi "The worker exited without reporting a final state.", và `vm delete` ngay sau đó bị từ chối vì máy còn `stopping`, nên `it-agent-*` và `it-snap-*` ở lại (2026-10-20 và 2026-10-22). Nay teardown dừng máy bằng `vm stop --force`, test fail nếu máy không thành `stopped` hay worker còn chạy, và chỉ khi đó mới kill worker; máy test đã tự kết thúc thì để nguyên. `vm delete` máy đang dừng chờ lần dừng đó, quá mốc 2 phút 50 giây thì cưỡng bức, rồi xóa; từ lúc xóa bắt đầu máy không nhận start, clone hay revert, và `vm_delete` chạy như job ([ADR-0031](adr/0031-jobs.md)) nên lệnh MCP trả lời trong `wait_seconds`. Supervisor quên bản ghi của máy chạy từ spec file một giờ sau khi máy dừng hay `failed`, như job; trong giờ đó `vm info <tên>` thấy nó, và `vm events <tên>` tìm được event của nó cả sau đó, kể cả máy đã xóa hay creation. Ngày 2026-10-22, `make integration` với `HypervisorEngine.carriesItsOwnDeviceIDs`, `GuestAgent` và `MultiInstanceWorker` qua 4/4: hai `uefi-ids` và các `s2-*` thành `stopped` ("osmatesd turned the machine off."), chỉ `s2-victim` mà test cố ý kill là `failed`, `it-agent` bị xóa, không worker nào còn chạy; `DaemonRestart` qua 3/3. `vm stop` rồi `vm delete` ngay một máy Debian của thư viện: delete chờ 3,7 giây rồi xóa, còn main `028e869` trả "is running. Stop it first." (2026-10-19). Lượt `make integration` ngày 2026-10-22 ở load 40-138 có 9 teardown thành `failed: Internal Virtualization error. The virtual machine stopped unexpectedly.`: Virtualization.framework báo lần dừng mà worker yêu cầu là lỗi khi process của máy thoát trước khi framework nghe thấy lần dừng, khoảng 8 giây sau. Nay worker báo lần dừng của chính nó (cưỡng bức, SIGTERM, cắt sau grace) là lần dừng đó và ghi lỗi của framework vào log ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md) point 3). Cùng lượt, `DaemonRestart.aRestartedDaemonLearnsTheRunningMachinesAgain` fail một lần: worker bỏ qua rejoin khi máy chưa chạy, và báo cáo `running` gửi trong lúc rejoin có thể tới daemon trước rejoin rồi bị từ chối; nay worker rejoin từ lúc check-in và báo lại trạng thái đã đổi ([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)). Sau đó, cũng ngày 2026-10-22 ở load 40-80, `AgentCore`, `AgentUpdate` và `DaemonRestart` qua 13/13 và mọi máy teardown dừng thành `stopped`.
- [ ] **FX-03** (P2, S) Windows chỉ có một kích thước màn hình suốt đời máy (ADR-0030); `WE-02` giải quyết, đánh dấu xong cùng `WE-02`.
  - Kết quả: kích thước và scale đổi khi máy đang chạy, theo cửa sổ hoặc `vm resize` (ADR-0044).
- [ ] **FX-04** (P2, S) Ổ đĩa quang không thay hay eject được khi máy chạy (ADR-0023).
- [ ] **FX-05** (P2, S) TPM không có EK certificate, PPI hay interrupt (ADR-0022); xem `WE-12`.
  - PPI có từ WE-12; EK certificate quyết định không làm ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md), [spike S9](spikes/2026-10-13-s9-tpm-ek-ppi.md)); còn interrupt.
- [ ] **FX-06** (P2, S) Guest trên engine chưa gõ được vào serial console (ADR-0018).
- [x] **FX-07** (P1, S) `FramebufferView` vẽ lại 30 lần mỗi giây kể cả khi không có gì đổi.
  - Chỉ vẽ khi bộ đếm frame tăng; dừng khi cửa sổ ẩn và không client nào chụp.
  - Kết quả ([ADR-0048](adr/0048-the-machine-window.md)): `NSView.displayLink` chỉ chạy khi GPU flush hay con trỏ đổi, ramfb lấy mẫu 2 lần mỗi giây khi GPU đang hiện, cửa sổ ẩn thì không làm gì. Ở màn hình đăng nhập của windev, main thread của worker bận 238/6294 mẫu `sample` trước (191 trong `FramebufferView`), 5/7656 sau; CPU của worker từ 12% xuống 7,7% (load average của host 11 đến 15).
- [x] **FX-08** (P1, S) Xcode và tool test của Xcode MCP không thấy test nào: scheme `OSMates` không có test plan, và Xcode không nạp test target của package nối vào project qua `XCLocalSwiftPackageReference`.
  - Xong khi: `GetTestList` trên scheme `OSMates` liệt kê test của package, `RunAllTests` pass với số test bằng `make test`.
  - Kết quả: package thành folder trong group `Packages` của project, `UnitTests.xctestplan` là plan của `OSMates`, scheme duy nhất. `GetTestList` thấy 445 test trong 11 target; `RunAllTests` pass 442 và bỏ qua 3, như `make test`. CI chạy `make build-tests` (ADR-0038).
- [x] **FX-09** (P0, S) Ổ host đầy thì guest trên engine treo im lặng: lúc cài Windows, `disk.img` ngừng ghi, frame đứng, CPU vẫn chạy.
  - Xong khi: hết chỗ thì máy tạm dừng với sự kiện nói rõ ổ host đầy, và chạy tiếp khi có chỗ.
  - Kết quả: sửa trong WE-04 (ADR-0046), đánh dấu xong cùng WE-04. `IntegrationTests.HypervisorEngine.pausesWhileTheHostDiskIsFull`: Ubuntu ghi đè block clone dùng chung rồi ghi vào lỗ trên volume 2 GB, mỗi lần đầy máy chuyển `paused` với "the volume holding … is full", qua 40 giây không I/O nào timeout, có chỗ thì chạy tiếp, dữ liệu đọc lại đủ. Test này qua trong `make integration` của main `0aed91d`, `067b3da`, `028e869` và `3e10fea` (2026-10-18 đến 2026-10-21).
- [x] **FX-10** (P0, S) Windows Setup thỉnh thoảng treo ở "Start boot option" của UEFI ở lần khởi động thứ ba, khi ổ host còn trống.
  - Xong khi: nguyên nhân có bằng chứng từ log hay probe của engine; `IntegrationTests.Windows` cài từ ISO và 20 lần restart, không lần nào dừng ở "Start boot option".
  - WE-13 không đóng được FX-10 (2026-10-13): lần treo duy nhất ghi lại (`it-win-2735cf`, WG-03) dừng ở đếm ngược "Start boot option" của lần khởi động thứ ba, `serial.log` hết ở banner firmware thứ ba, không có dòng `BdsDxe`, worker 95,8% CPU, host còn 49 GiB. Lúc đó không có phím nào gửi tới máy (Return chỉ bấm ở lần khởi động đầu, và với PlatformBootManagerLibLight Return là phím continue, chỉ làm đếm ngược kết thúc sớm), còn `BootNext` chỉ đổi lần khởi động đầu. Nguyên nhân khác, giả thuyết GIC của thiết kế FX-10 còn nguyên. Ngày 2026-10-14 WE-13 boot Setup từ đĩa trả lời không cần phím, nhưng không đổi gì ở lần khởi động thứ ba, nên FX-10 vẫn mở. Lần cài ở bước Integrate của WE-13 không treo ở cả ba lần boot; một lần sạch không chứng minh gì.
  - Kết quả ([ADR-0018](adr/0018-hypervisor-engine.md), engine giữ nguyên như sửa ở 3dba73c): `hv_gic_reset` reset distributor và redistributor nhưng để nguyên CPU interface của từng vCPU, nên priority của ngắt đang active lúc reset còn trong `ICC_AP1R0_EL1`. EDK2 đặt binary point 7, khi đó priority nào còn lại cũng chặn mọi ngắt của firmware: probe `reset` của state probe (`clearsTheActivePrioritiesAResetKeeps`) cho 0x10, 0x80 và 0xC0 đều chặn timer, vCPU quay WFI; với binary point của Linux thì 0xC0 không chặn. Giữ 0x80 trên vCPU 0 sau `reset` của UEFI shell: màn hình đứng ở "Start boot option" 60 giây, không có dòng `BdsDxe`, worker khoảng 100% CPU, giống triệu chứng lần treo của WG-03; engine khôi phục thanh ghi ICC lúc bật thì shell lên lại sau 11 đến 12 giây, 5/5 lần. Ubuntu reset bằng sysrq từ vCPU 1 để lại IPI dừng của Linux active ở 0xC0 trên vCPU 0: giữ lại thì firmware đứng ở "Start boot option", khôi phục thì Ubuntu boot. Trên clone của base, log tạm mọi lần reset: 22/22 lần restart thường không để lại gì, vCPU gọi reset là 0 đến 3; bugcheck bằng bàn phím để 0x10 active trên mọi vCPU bị dừng; bugcheck chạy trên vCPU 2 thì vCPU 0 bật lên còn 0x10, engine xoá đi và Windows boot lại sau 10 giây. Lần treo trong Setup chưa tái hiện trên Windows: WG-03 không có log, nên chưa biết lúc đó vCPU 0 có giữ priority hay không, chỉ có triệu chứng giống (đếm ngược đứng, không có dòng `BdsDxe`, worker 95 đến 100% CPU). Vì không tái hiện được, FX-10 đóng dựa trên probe, bản sửa từ 3dba73c và các lần cài từ ISO sau đó. Từ 3dba73c, 37 lần cài từ ISO qua đủ 3 lần boot của Setup (có main-verify trên 028e869 và 3e10fea, lần chạy ISO của FX-26 và của FX-29, và hai lần của WG-04 quá 3600 giây vì host); hai lần quá 3600 giây của QA-08 cũng do host (load 20 đến 106, swap 11 đến 14 GB), lần có `serial.log` thì cả ba lần boot đã qua đếm ngược. Bước `restarts` mới của `IntegrationTests.Windows` (từ ISO, hay khi nêu tên) restart 20 lần trên clone của base: firmware chạy Windows Boot Manager 11 đến 18 giây sau `shutdown.exe`, không lần nào dừng ở "Start boot option".
- [x] **FX-11** (P1, S) `vm create` coi `vm stop` của người dùng là Setup đã xong: không phân biệt guest tự tắt với một lần dừng.
  - Đã làm ([ADR-0072](adr/0072-guest-side-faults.md)): supervisor đánh dấu máy khi trạng thái thành `stopping`; máy đang cài chỉ vào thư viện khi dừng mà không ai yêu cầu, còn lần dừng có người yêu cầu (`vm stop`, `--force`, Shut Down hay Force Stop ở cửa sổ, Quit, Force Quit) làm lần tạo hỏng với "Windows was stopped before Setup finished." và giữ lại cho Resume hay Delete. Worker báo `stopping` rồi `stopped` khi SIGTERM tắt máy (máy tắt trước, không chờ osmatesd trả lời) và khi guest tắt theo Shut Down của cửa sổ; vòng restart do OSMates cắt chỉ báo `failed`. Lỗi cài là `installationFailed`. Job revert bị hủy (`vm_revert`, hủy bằng `job_cancel` hay `osmates job cancel`) thì thôi chờ ngay và không revert; `osmates snapshot revert` không phải job, Control-C của nó không hủy lần revert. Trên code cũ, các unit test mới cho lần dừng có người yêu cầu, SIGTERM, Shut Down của cửa sổ và revert bị hủy đều hỏng; các test giữ lần guest tự dừng sau thông báo hay sau lần bấm lỗi và vòng restart qua trên code cũ nhưng hỏng khi bỏ phần sửa tương ứng; `cancellingAMacOSInstallAfterItsCheckInDiscardsItAtOnce` giữ hành vi của ADR-0063, có từ FX-27. Trên clone của `winbase-dd8add0`, SIGTERM cho worker của build này ra `stopping` rồi `stopped` (worker của main chỉ ra `stopped`), Windows tự `shutdown /s` ra `running` rồi `stopped`.
  - Kết quả: từ ISO (Windows 11 Pro 26H2), `IntegrationTests.Library` pass 10/10, `stoppingAnInstallFailsItsCreation` làm lần tạo hỏng 30,9 giây sau `vm stop`. `vm stop` một lần tạo khi guest agent đã trả lời, gần cuối Setup: agent tắt Windows, `vm create` thoát mã 1 sau 27,6 giây với "The installation failed: Windows was stopped before Setup finished.", `vm list` giữ lần tạo `interrupted` với câu đó, không có máy trong thư viện, không còn worker, bundle đang tạo và mục Keychain còn cho Resume. `vm create --resume` chạy lại Setup, `vm stop --force` làm nó hỏng như vậy sau 1,1 giây; `vm delete` xóa cả bundle lẫn mục Keychain. Lần tạo không ai dừng vẫn vào thư viện khi Setup tự tắt máy. Các bước Windows của selector trên clone của `winbase-dd8add0` qua, trừ `disk` và `servicing-stop`, hỏng cả với build của main trong cùng lần giữ lane (host bận; agent mất lúc chép bản cập nhật, trước phần dừng).
- [x] **FX-12** (P1, S) `vm text` không có hạn chờ Vision; một lần treo trong `RecognizeTextRequest.perform`.
  - Kết quả: FX-29 làm `withDeadline` và hạn 3 phút cho mỗi lần đọc của `VisionTextRecognizer` (`VisionError.timedOut`) ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); đánh dấu xong cùng FX-29, fx-host không làm lại.
- [ ] **FX-13** (P1, S) Dán trên macOS đôi khi hết 10 giây vì `pbcopy` chưa xong; ba lần trong một lượt kiểm, lúc host đang swap.
- [ ] **FX-14** (P1, S) Đăng nhập Windows ngay khi màn hình đăng nhập hiện sau lần khởi động nguội chậm mất mật khẩu, 1 trong 6 lần (ADR-0037).
  - Probe P4 (2026-10-22, clone của `winbase-dd8add0`, Windows 11 Pro 26H2): Escape ở màn chắn nhấc màn chắn như Control; ở ô mật khẩu, trống hay có chữ, Escape không làm gì (chữ đã gõ vẫn còn); ở "The password is incorrect" thì Escape, Control và phím chữ không làm gì, chỉ Return đóng thông báo. Không phím nào đưa LogonUI về màn chắn, nên cách của thiết kế (Escape, rồi Control phải làm đổi màn hình) không dùng được. Build của main, host load 28 đến 60: `vm sign-in` ngay khi `vm info` báo màn hình đăng nhập mất mật khẩu 6/6 lần; lần thử lại qua ngay ở 5 lần, lần còn lại cần 3. Nguyên nhân: 1,4 đến 1,9 giây đầu màn hình đen và đứng yên, không có frame nào, nên lần chờ đứng yên 300 ms qua, Control mất, và hiệu ứng hiện màn chắn (khoảng 50 frame) làm lần chờ đổi màn hình qua; phím rơi vào màn đen hay vào màn chắn chưa nhấc. Ở load 83 đến 147, chờ màn hình vẽ xong rồi mới làm các bước cũ chỉ qua 2/5 (bước cũ 1/5): khoảng nghỉ giữa các frame của hiệu ứng nhấc màn chắn dài hơn 300 ms nên mật khẩu bị gõ dở. Số frame không cho biết LogonUI đã nhận phím, nên cách dự phòng của Q3 (chờ đứng yên như thiết kế, bỏ Escape) không sửa được lần mất đã đo và không làm. FX-14 còn mở; chủ dự án chọn cách 1 (2026-10-22): agent Windows báo ô mật khẩu của LogonUI có focus bàn phím chưa, đọc bằng UI Automation từ một helper LocalSystem trên desktop Winlogon, probe trước, làm thành item riêng có phụ lục design.
- [ ] **FX-15** (P1, S) Mật khẩu tài khoản local do answer file tạo có thể hết hạn sau 42 ngày; kiểm `net user` và đặt không hết hạn nếu đúng.
- [x] **FX-16** (P2, S) Hai lần `make integration` chạy cùng lúc dọn máy của nhau; cần lock cho cả lần chạy.
  - Kết quả ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md) point 10): `make integration`, `make windows-base`, `make contract` và `make uitest` chạy dưới `lockf -k` trên `com.osmates.OSMates.integration.lock` trong thư mục tạm của user, kể cả lúc build; lần chạy giữ lock ghi checkout, pid và giờ bắt đầu vào file. Test chạy bằng `swift test` không qua make lấy cùng lock bằng `flock` trước khi đăng ký daemon; sau mỗi lần kill daemon test kiểm daemon chạy từ build của nó. Ngày 2026-10-22, trong lúc một `make integration` chạy: `lockf -ks -t 0` trả 75, `make integration` thứ hai in "Waiting for the integration run of <checkout> pid <pid> since <giờ>" rồi chờ, và một `swift test` chạy tay chờ sau một lock giữ bằng tay 4 phút, lấy lock đúng giây lock đó được nhả. Test guest và công cụ Windows trong `.cache` do chính make người gọi chạy dựng trước khi lấy lock, vì `make -o` không tới make con: `make -n` với ba cờ `-o` của main-verify không còn lên lịch `fetch-test-tools.sh`, bỏ ba cờ đó thì có.
- [ ] **FX-17** (P2, S) `IntegrationTests.HypervisorEngine.joinsItsNetworkThroughVirtioNet` một lần nhận SHA-256 khác cho 512 MiB tải từ host (2026-10-12, build WE-04 có probe Doorbell Buffer Config, host load average 200); không rõ là thiếu byte hay sai byte.
  - Không lặp lại: bản WE-04 pass 8/8, origin/main 5/5. Khi 48 tiến trình chiếm 12 nhân của host, mỗi bản hỏng 1 trong 3 lần vì chậm: WE-04 tải 5.8 MB/s và quá 300 giây nhưng hash và độ dài đúng, main thì boot treo (soft lockup).
  - Đường NVMe không ghi bộ nhớ guest sau completion, reset hay Delete SQ (`NVMeTests`, có `dropsAReadWhoseSyncOutlastsAReset`). Test nay ghi độ dài và mã thoát của `curl` cạnh hash, và `ByteServer` làm lại `read`/`write` bị EINTR thay vì cắt kết nối.
- [x] **FX-18** (P0, M) `vm stop` cắt điện máy Windows đang rảnh: khi power plan đã tắt màn hình (mặc định sau 5 phút), Windows dùng lần bấm nút nguồn ACPI để bật màn hình lại chứ không shutdown, nên sau 30 giây worker tắt cứng máy và lần boot sau có Kernel-Power 41. ACPI của engine đúng như máy virt của QEMU.
  - Xong khi: worker nhờ guest agent tắt máy trước (`power/off` gọi `InitiateShutdownW`), nút nguồn chỉ là đường lui khi agent không trả lời; lần dừng phải tắt cứng thì trạng thái `stopped` nói rõ. `IntegrationTests.Windows` dừng máy đã tắt màn hình ở desktop có chương trình không chịu đóng và ở màn hình đăng nhập, mỗi lần trong 28 giây, không có Kernel-Power 41, và vẫn dừng sạch bằng nút nguồn khi service của agent đã dừng.
  - Cùng UI-03 ([ADR-0048](adr/0048-the-machine-window.md)): máy người dùng pause thì `vm stop` resume trước rồi hỏi agent; Shut Down trong cửa sổ máy vẫn chỉ bấm nút nguồn vì `power/off` đóng app không hỏi lưu.
  - Kết quả ([ADR-0049](adr/0049-shut-down-through-the-guest-agent.md), merge ở #20): worker hỏi agent `power/off` trước, nút nguồn chỉ khi agent không trả lời, từ chối hay không có; lần dừng phải tắt cứng thì `stopped` ghi "so the machine was turned off as by a power cut" (`VirtualMachineRunnerShutdownTests`). Lượt ISO của main `3e10fea` ngày 2026-10-22 qua cả 45 bước: bước `stops` dừng Windows đã tắt màn hình ở desktop có form không chịu đóng, trên desktop và ở session 0, rồi ở màn hình đăng nhập, mỗi lần trong 28 giây, không bấm nút nguồn, User32 1074 ghi `osmates-agent.exe` cả hai lần, không thêm Kernel-Power 41; bước `power-button` dừng bằng nút nguồn trong 28 giây khi service của agent đã dừng, `winlogon.exe` khởi động lần tắt, không thêm Kernel-Power 41. Lượt ISO của `028e869` (2026-10-19) cũng qua hai bước này.
- [ ] **FX-19** (P0, M) Windows bugcheck 0xEF sau khi clone máy đang chạy trên engine: sau `clonefile`, hay lúc xóa một clone cùng khối, APFS giữ cả đọc lẫn ghi vào `disk.img` 5 đến 29 giây với image nhiều extent và host tải cao; StorNVMe hết timeout 10 giây và reset controller, nhưng CSTS.RDY chỉ xóa khi mọi lệnh trên host đã xong, quá CAP.TO 2 giây, nên StorNVMe bỏ đĩa và mọi I/O trả `STATUS_NO_SUCH_DEVICE`. Lúc máy nguồn đứng I/O là FX-21.
  - Xong khi: một cách tái hiện tất định fail trước bản sửa và pass sau; `IntegrationTests.Windows` từ ISO qua bước clone và bước `osmates run --desktop`.
  - Đã làm ([ADR-0052](adr/0052-nvme-resets-without-waiting-for-the-host.md)): dữ liệu đi qua buffer riêng của mỗi luồng I/O, bộ nhớ guest chỉ được chép trong generation của lệnh, reset không chờ host; lệnh sau reset chạm khối của một lần ghi còn treo thì chờ nó xong; ghi trên host dùng tối đa 16 luồng. Giữ mọi lần ghi 13 giây trên host: bản cũ bugcheck 0xEF 2/2 lần, bản sửa 0/3 với 1 lần reset; giữ ghi 30 giây và cả đọc lẫn ghi 26, 30 giây vẫn sống với 2 đến 3 lần stornvme 129, fio --verify không lỗi, đọc vẫn chạy mỗi giây khi ghi bị giữ; giữ 50 giây: 5 lần reset, đọc của fio lỗi; 60 giây: 6 lần reset, cả hai job fio lỗi; cả hai không bugcheck; firmware qua 13 giây giữ I/O lúc boot. fio bản Debug, mỗi job ba lần: bản sửa ở host load 19 đến 25 đọc 4,22 đến 4,42 GB/s và 72.700 đến 75.100 IOPS, ghi ngẫu nhiên 64 KiB 0,25 đến 0,52 GB/s; bản cũ ở load 20 đến 23 là 3,41 đến 4,39 GB/s, 80.400 đến 81.700 IOPS và 0,32 đến 0,67 GB/s; lần đo đầu của bản sửa, load tăng từ 11 lên 42, chỉ 21.700 đến 66.700 IOPS. Không chèn giữ: `vm clone` windev đang ghi, host load khoảng 20, giữ đọc và ghi trên host tới 23,2 giây, Windows reset 2 lần rồi chạy tiếp, không boot lại. `IntegrationTests.HypervisorEngine` pass 13/13. Ngày 2026-10-14: giữ ghi 13 giây thêm 3 lần với tải chạy, bản sửa 0/6 lần bugcheck; 5 vòng clone và 3 lần `osmates run --desktop` ở host load 32 đến 165, có lần host tự giữ đọc và ghi 24 giây, không boot lại; `IntegrationTests.Windows` từ ISO pass, không reset sau bước nào.
- [ ] **FX-20** (P0, M) Guest Linux có kernel trang 4 KiB trên Virtualization.framework mất bộ nhớ khi guest đọc đĩa qua block device thô rồi Mac nén hay swap bộ nhớ của guest, chỉ khi đĩa gắn caching mode `automatic` (mặc định của framework) hay `uncached` (báo cáo bên ngoài, trên macOS 26.6 và 27).
  - Đĩa ghi được của OSMates đã gắn `cached`; đĩa chỉ đọc (seed cloud-init, ISO) gắn bằng `VZDiskImageStorageDeviceAttachment(url:readOnly:)`, tức `automatic`.
  - Mọi đĩa của máy Linux, kể cả đĩa chỉ đọc, gắn `cached`.
  - Xong khi: probe cho guest đọc đĩa thô (`dd` từ block device) rồi ép host nén khoảng 3 GB bộ nhớ của máy; một hàng đối chứng chỉ có trong test gắn đĩa `automatic` và tái hiện được lỗi, không thì probe chưa đủ và FX-20 còn mở; Debian 13, Ubuntu 26.04 và Fedora 44 với cách gắn của sản phẩm, mỗi bản 8 lần, không lần nào mất bộ nhớ; kết quả ghi vào ADR.
  - Nếu vẫn tái hiện với `cached`: kernel 16 KiB cho distro có nó, cảnh báo cho distro không có, máy dừng với sự kiện nêu lỗi kernel; ADR ghi kernel 16 KiB mất Rosetta cho Linux (LX-06).
- [ ] **FX-21** (P0, L) Máy đang chạy đứng I/O sau clone, snapshot hay khi xóa một bản cùng khối, trên cả hai engine ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)):
  - Nguyên nhân, đo trên host: sau `clonefile` hai file chung một data stream (cùng clone-id của `getattrlist`); file nào được ghi trước thì APFS tách stream cho nó, mất thời gian tăng theo số extent: 20 đến 23 giây cho bản sao của windev (295.835 extent) ở tải 7 đến 14; file kia không phải trả. Xóa một bản cùng khối là 12 đến 55 giây việc của APFS. Đo trong FX-19: 5,1 đến 26,3 giây đứng I/O sau hold, 9 đến 29 giây khi xóa clone cùng khối ở host tải 28 đến 230; Windows chịu khoảng 4 lần reset StorNVMe (40 giây) rồi I/O lỗi ([ADR-0052](adr/0052-nvme-resets-without-waiting-for-the-host.md)). windev có 19 data run: phân mảnh do copy-on-write sau clone và snapshot, không do lỗ.
  - Bản sao trả việc trong hold: engine giữ đồng hồ guest đứng yên, Virtualization.framework trong `pause()`, cả hai ngoài main thread; hold không bao giờ chép dữ liệu (`COPYFILE_CLONE_FORCE`). Agent đặt lại giờ sau mỗi snapshot; `vm stop` lúc đang snapshot chờ snapshot xong rồi mới tính 30 giây; cửa sổ ghi "Taking Snapshot".
  - Image còn chung stream (`ATTR_CMNEXT_CLONE_REFCNT` lớn hơn 1) trả việc lúc máy start, trước khi guest chạy: phủ clone máy dừng, snapshot máy dừng, revert, cloud image.
  - Xóa không chặn ai: file còn chung stream xóa ngay vì không tốn gì; phần còn lại vào `.trash` của thư viện, xóa nền từng cái với `IOPOL_THROTTLE`. Engine đóng disk image trước khi báo máy dừng, và trên cả hai engine máy chỉ bị xóa sau khi worker của nó thoát, hay 10 giây sau khi máy dừng (worker giữ cửa sổ máy đã dừng thì nhả máy lúc đó rồi ở lại), máy dùng một lần lẫn máy thường, để trash giải phóng các khối chứ không phải lúc worker thoát; trong lúc chờ, máy không start, clone, snapshot, revert, compact hay xóa lần nữa được, và chỉ bị xóa nếu hết chờ mà vẫn dừng. Revert đổi chỗ bằng `RENAME_SWAP`.
  - `vm info`, `vm_info` và thư viện báo đĩa phân mảnh; `osmates vm compact` và Compact Disk… viết lại `disk.img` theo khối 1 MiB khi máy dừng, giữ danh tính máy, snapshot và clone. Bản chép có số mảnh như một file mới ghi tuần tự trên cùng volume: bản sao của windev từ 334.613 xuống 100.438 extent, 2,01 mỗi MiB với 71 GB trống, hold sau đó trung vị 0,9 giây so với 1,8.
  - Worker giữ một activity user-initiated và latency-critical khi máy chạy, để App Nap không kìm nó lúc cửa sổ ẩn: không có nó, với 12 spinner trên host, mọi luồng của worker xuống priority 4 sau khoảng 90 giây và guest ghi tới 11,8 giây dù không clone hay snapshot.
  - Riêng host cũng làm guest ghi quá 1 giây: trên clone của windev phân mảnh như suite (968.026 extent), 4 trong 9 cửa sổ không có thao tác nào của OSMates có lần ghi 1,1 đến 1,5 giây lúc các build khác chạy, còn từ mark tới hết lượt ghi kế tiếp của tải, snapshot (hold 15 đến 20 giây) chỉ 89 đến 376 ms và xóa snapshot, tính cả 46 đến 71 giây của trash, 155 đến 541 ms. Bản sao tách xong thì không còn gì cho lần sync sau (6 đến 141 ms), và mỗi lần ghi kèm sync lâu của file nguồn sau đó đi cùng một lần lâu của file không chung khối nào, như khi không tách; xóa theo bước `ftruncate` chậm gấp 3 mà không ngắn hơn. Nên mỗi bước của suite chỉ bắt đầu khi tải đã chạy 30 giây không có lần ghi nào tới nửa giới hạn của bước, tối đa 5 phút; tải Windows ghi kèm bộ đếm của guest, và suite đặt lần ghi lâu nhất sau mark, lúc bước trả về, lượt ghi kế tiếp và lúc trash xong.
  - Image của máy đang chạy tự sync chậm: với tải của suite, `F_FULLFSYNC` của engine lên image mất từ 1 giây trở lên 9 đến 16 lần mỗi phút dù không có thao tác nào, image phân mảnh hay đã compact (32.713 extent), trước, trong và sau trash; trash không làm nó nhiều hơn, còn file không chung khối chỉ tới mức đó tối đa 4 lần mỗi phút. Trash kéo dài 30 đến 270 giây nên cửa sổ 1 giây phủ cả trash bắt phải đuôi đó (4,3 giây trong trash 214 giây, 1,7 giây chờ một lần sync image 1,8 giây trong trash 270 giây). Nên cửa sổ 1 giây của bước xóa dừng ở lúc lệnh xóa trả về cộng lượt ghi kế tiếp của tải; trong lúc trash xóa, guest theo giới hạn 10 giây và lần ghi lâu nhất có trong log; 1 giây của chính trash được chứng minh trên host bằng `IntegrationTests.HostStorage`. Đuôi flush của engine là FX-28.
  - Trong suite Windows đó là 8 bước có tên trong bảng của QA-08 ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md)), giữa `disk` và `bitlocker`: `disk-fragment`, `disk-snapshot`, `disk-clone`, `disk-clone-boot`, `disk-clone-delete`, `disk-desktop-run`, `disk-snapshot-delete`, `disk-compact`. Mỗi bước có tải riêng, tự lấy bản sao hay snapshot nó cần khi bước trước không để lại, chạy riêng lẻ được và chạy lại được trên cùng máy; đĩa còn từ 400.000 extent trở xuống (base 170.320, bản sao của windev 334.613, sau khi phân mảnh 704.343 đến 971.771) thì runner phân mảnh trước. `snapshot-revert` xóa snapshot của nó qua trash khi kiểm xong.
  - Xong khi:
    - Cách sửa có bằng chứng; số đo trước và sau ghi vào ADR.
    - `DiskImageFileTests` thấy bản sao có clone-id mới còn file gốc giữ clone-id cũ; `IntegrationTests.HostStorage` thấy file gốc ghi lần đầu sau clone mất dưới một phần mười thời gian tách của bản sao.
    - Trên một clone của windev (khoảng 296.000 extent) đang ghi WriteThrough ở host tải cao (12 spinner): năm vòng `vm clone`, start, stop, delete, ba lần `osmates run --desktop` và ba snapshot cùng lần xóa chúng không có stornvme 129, không bugcheck, không lần ghi nào trong guest quá 10 giây theo đồng hồ guest (mục tiêu 2 giây); độ dài mỗi hold và mỗi lần xóa có trong log.
    - `vm compact` đưa đĩa đó về số mảnh mà chỗ trống của volume cho phép, như một file mới ghi tuần tự trên cùng volume (volume đầy 83 đến 85% của máy dev: 1,3 đến 1,7 extent mỗi MiB cho 16 GiB, GiB cuối tới 2,1), và `vm info` thôi báo phân mảnh; Windows boot lại, `chkdsk /scan` sạch; hold sau đó ngắn hơn trước.
    - `IntegrationTests.Windows` (các bước `disk-fragment` tới `disk-compact`) và `IntegrationTests.CloudImages` snapshot, clone và xóa máy Windows trên engine và Debian trên Virtualization.framework có đĩa đã phân mảnh trên host trong lúc guest ghi, theo đồng hồ guest: phần do hold và lệnh xóa gây ra (từ mark tới hết bản sao hay snapshot, hay tới khi lệnh xóa snapshot, xóa clone trả về, cộng lượt ghi kế tiếp của tải; bước bắt đầu khi host đã yên 30 giây) không có lần ghi nào quá 1 giây; lúc guest của bản sao boot, `osmates run --desktop` và guest trong lúc trash xóa theo giới hạn 10 giây, mục tiêu 2 giây cho boot và `run --desktop`, và lần ghi lâu nhất trong trash có trong log. Trash tự nó giữ 1 giây trên host: `IntegrationTests.HostStorage` ở mật độ của suite fail khi file nguồn ghi kèm sync từ 1 giây trở lên lúc trash xóa bản sao mà file không chung khối không đứng cùng lúc, và khi file đó trong trash tới 1 giây và lâu hơn lần lâu nhất của chính nó trong phút trước hold; chạy 3 lần liền trên máy dev như nó đang chạy đều qua. Với Virtualization.framework, nếu bộ đếm của guest vẫn chạy trong `pause()` thì không lỗi I/O, không hung task, độ dài pause có trong log.
- [ ] **FX-22** (P3, S) Windows ghi event 1040 và 1041 của TPM-WMI mỗi lần boot, "Cannot be attested", vì TPM không có EK certificate ([spike S9](spikes/2026-10-13-s9-tpm-ek-ppi.md)). Attestation chỉ tin cert của các hãng TPM Microsoft công bố, nên không tự ký được; cần quyết định có ghi vào known issues (RL-12) hay không.
- [x] **FX-23** (P0, M) `keyboard-bugcheck` của QA-08 trượt 2/6 lần trên clone giữ lại, phím gửi khoảng một phút sau lần khởi động lại, MCP không báo lỗi. Log worker cho thấy phím không mất: cả 6 lần Windows đều bugcheck (driver dump mở đĩa NVMe với một cặp hàng đợi 32 entry 26 đến 33 giây sau khi bước bắt đầu, rồi firmware boot lại); hai lần trượt là phép kiểm của bước, ở hai lần bugcheck chỉ 45 và 62 giây sau lần boot từ bugcheck trước, khi số WER 1001 đếm qua agent không tăng trong 300 giây. USB của engine vẫn khác bàn phím thật: bàn phím và tablet không khai remote wakeup (`bmAttributes` 0x80), `GET_STATUS` luôn 0, report đến lúc port ở U3 chờ im lặng, port về U0 không phục vụ TD đang chờ.
  - Làm: probe trước trên clone của `winbase-409f8a5` (log mỗi lần ghi PORTSC kể cả port 3 của agent, SET/CLEAR_FEATURE remote wakeup, độ trễ report, DTR của agent; mỗi lần chạy in từng lần poll, Kernel-Power 41, WER 1001, volmgr, MEMORY.DMP; phím sau 10 phút rảnh). Bàn phím và tablet khai remote wakeup (0xA0); mỗi thiết bị giữ `DEVICE_REMOTE_WAKEUP`, `GET_STATUS` báo nó, reset xóa nó, thiết bị không khai thì stall. xHCI đưa port U3 đang enable sang Resume với PLC và Port Status Change Event khi thiết bị đã bật remote wakeup có input, sớm nhất 5 ms theo đồng hồ guest sau U3, kiểm trên queue riêng dừng cùng máy; port về U0 thì phục vụ slot của nó; report tới đúng thứ tự, mỗi cái một lần; log đổi link tối đa 16 dòng mỗi phút. `keyboard-bugcheck` xét theo lần boot mới và Kernel-Power 41 BugcheckCode 226 thay vì WER 1001 qua `try?`, nói rõ phần nào hỏng, không gửi lại phím.
  - Xong khi: báo cáo probe nêu nguyên nhân hai lần trượt, lỗi engine probe tìm ra (kênh agent, NVMe lúc ghi dump) sửa trong FX-23 có test; `keyboard-bugcheck` qua hai lần liền trên clone giữ lại, hai cặp, một cặp chạy sát nhau như lúc trượt; bước `keyboard-wake`: sau 10 phút không input với mặc định của Windows, phím và di chuột của agent tới form đích, đúng thứ tự, mỗi cái một lần; `IntegrationTests.HypervisorEngine` có Ubuntu autosuspend bàn phím và tablet rồi nhận mọi phím và lần di chuột, đúng thứ tự, mỗi cái một lần, qua hai chu kỳ suspend, và test này fail trên main; sau khi bật selective suspend cho hai thiết bị HID, nếu probe thấy Windows suspend chúng thì port 1 và 2 vào U3 với remote wakeup bật và phím, di chuột gửi sau đó đều tới, hai lần, còn không thì ADR ghi lại và bước kiểm bit wake capability; lần chạy ISO cuối qua mọi bước.
  - Kết quả ([ADR-0059](adr/0059-usb-remote-wakeup.md)): phím không mất; hai lần trượt là WER 1001 mất khỏi System log khi bugcheck 13 và 28 giây sau một lần boot, Kernel-Power 41 vẫn có. Probe không thấy lỗi engine ở kênh agent hay NVMe lúc ghi dump. Trên tree cuối, clone giữ lại: `keyboard-wake` qua (`DeviceSelectiveSuspended` 1, port 1 và 2 vào U3 với remote wakeup bật, thiết bị đánh thức port sau khoảng 630 giây ở U3, port về U0 khoảng 50 ms sau, phím rồi di chuột tới sau 0,23 giây, hai lần), rồi `keyboard-bugcheck` qua hai lần liền. `IntegrationTests.HypervisorEngine.wakesTheSuspendedKeyboardAndTablet` qua, fail trên main. Lần chạy base qua 37 bước (`install` bỏ qua), lần chạy ISO qua 38/38 trong 59 phút (bảng 38 bước trước khi có `elements` của WG-08).
- [ ] **FX-24** (P1, M) Phím và nút chuột của một caller MCP còn giữ trong guest khi caller đó kết thúc: `osmates mcp` bị kill giữa `hold_key`, hay một `key_down` hoặc `left_mouse_down` không có lần nhả, ở lại tới khi caller khác nhả, máy pause hay `osmatesd` restart, vì request tới worker không kèm caller ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)).
  - Xong khi: worker biết caller của từng phím và nút đang giữ và nhả chúng khi phiên của caller đó kết thúc, không đụng phím caller khác giữ; có test cho `osmates mcp` bị kill giữa `hold_key`.
- [x] **FX-25** (P1, M) Đọc file trong share trên Windows đôi khi lỗi "Error performing inpage operation" (`ERROR_SWAPERROR`, `STATUS_IN_PAGE_ERROR`), nhiều hơn khi đọc song song và khi Mac bận: `viofs` 0.1.302 khóa buffer đọc của `virtiofs.exe` bằng `WdfRequestProbeAndLockUserBufferForWrite` trong `EvtIoDeviceControl` của một queue sequential, không qua `EvtIoInCallerContext`; KMDF trả IRP trước khi nhả queue, nên lần đọc tới trong khe đó được giao từ DPC, ở `DISPATCH_LEVEL` trong process khác, và việc khóa lỗi trước khi request vào thiết bị ([ADR-0062](adr/0062-share-reads-that-viofs-fails.md)). Upstream: issue 1659 của virtio-win, sửa trong PR 1633 và 1669 (chưa merge, chưa có bản phát hành).
  - Không đổi thiết bị (độ sâu queue, cỡ request và lúc báo đều ở trước khe đó; QoS user-initiated của vCPU trong WE-15/17 chỉ thu hẹp khe); không dùng bản virtio-win cũ hơn (thiếu bản sửa tràn stack của `virtiofs.exe` với tên dài); không sửa, build lại hay ký lại `viofs` và `virtiofs.exe`; không ghim CPU hay interrupt; không đọc file của share từ phía Mac thay cho guest.
  - Agent đọc lại tối đa 3 lần ở cùng offset khi Windows trả `ERROR_SWAPERROR` (`file/read`, `file/digest`, `archive`), nên `vm copy` một file, tool file của MCP và `vm clipboard read --files` từ share không lỗi vì nó. `vm copy` một thư mục chạy `tar` của Windows nên vẫn có thể lỗi, copy lại là được; chương trình khác trong Windows cũng vậy. Known issue trong README, ADR-0043 và RL-12, kèm một câu: theo code, hiếm khi một lần đọc có thể ra sai byte mà không báo lỗi, chưa test nào thấy.
  - Xong khi: trên clone của winbase, log của `virtiofs.exe` và WinFsp cho thấy READ lỗi không có reply và Read trả `c0000006`; bật KMDF Verifier cho `VirtioFsDrv` thì không còn lỗi 999 mà các lần đọc lỗi trả `c0000002` (lỗi IRQL của `WdfRequestProbeAndLockUserBufferForWrite`); tỉ lệ lỗi đo khi tắt debug log, cạnh 12 spinner, ghi vào ADR; 10 lần `vm copy` file đó cạnh một luồng đọc với agent mới đều đúng hash (số lần lỗi với agent của main ghi vào ADR); bước `shares-reads` của `IntegrationTests.Windows` (hai `Get-FileHash` 4 KiB cùng một file 1 GiB và một `vm copy` qua agent cùng lúc) không có lần đọc nào sai SHA-256, không lỗi nào khác lỗi in-page, `vm copy` luôn đúng hash, lỗi in-page nếu có được ghi là known issue FX-25 (intermittent), chạy được hai lần trên cùng clone; nếu chủ dự án chọn đăng comment ở issue 1659 thì link có trong ADR.
  - WG-02 tính là xong dù còn lỗi này nếu: chưa thấy lần đọc nào ra sai byte trong `shares`, `shares-reads` và các lần chạy của agent; lỗi duy nhất là lỗi in-page và đọc lại thì qua; bản copy file của OSMates luôn qua; known issue đã ghi. Khi virtio-win phát hành bản có PR 1633 hoặc 1669 với `viofs` Arm64 ký attestation: lấy mọi driver như `ThirdParty/virtio-win` quy định, chạy `shares-reads` đủ số vòng ADR ghi cạnh cùng số spinner mà không có lỗi in-page, rồi bỏ đọc lại của agent, retry của `shares` và known issue.
  - Kết quả ([ADR-0062](adr/0062-share-reads-that-viofs-fails.md)): trên clone của winbase (build 26300.9457), cạnh 12 spinner và tắt debug log, hai `Get-FileHash` 4 KiB cùng lúc lỗi in-page cả 10/10 vòng, một luồng đọc 1 MiB qua 10/10; log có 4 READ không reply, mỗi cái kèm Read trả `c0000006`; bật KMDF Verifier thì 17/20 luồng đọc lỗi "Incorrect function" với Read trả `c0000002`, không còn `c0000006`. `vm copy` cạnh một luồng đọc: agent của main lỗi 10/10 (`os error 999`), agent mới đúng hash 10/10, `vm clipboard read --files` cũng đúng hash. `shares-reads` qua hai lần trên cùng clone, không lần đọc nào sai byte. Comment cho issue 1659 là bản nháp trong ADR, chưa đăng.
- [x] **FX-26** (P1, M) Giờ của Windows lệch khoảng 7 giờ trong lúc cài trên engine (Mac ở UTC+7): PL031 của engine đếm UTC, EDK2 trả `GetTime` không có múi giờ (Kernel-Boot 238: bias 2047), Windows đọc RTC là giờ địa phương, còn answer file chỉ đặt `TimeZone` UTC ở oobeSystem, nên tới oobeSystem Setup chạy ở múi mặc định (Pacific với en-US) và UTC của Windows là RTC cộng 7 giờ: ESENT 508 mang giờ tương lai, Kernel-General 1 lùi đồng hồ 25.200.000 ms ở oobeSystem. `RealTimeIsUniversal` chưa đặt.
  - Cách sửa ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)): RTC của máy Windows giữ giờ địa phương theo múi của máy như PC; PL031 lưu offset guest đặt vào file `clock` trong bundle, ghi tối đa mỗi giây một lần và một lần nữa trước khi máy dừng; answer file đặt `TimeZone` ở cả specialize; Windows 11 26H2 trên Arm không bao giờ ghi RTC (day-0 2026-10-19: `Set-Date`, `tzutil`, W32Time resync và shutdown đều không tới PL031), nên host giữ offset: agent báo UTC offset hiện tại của Windows (`GetDynamicTimeZoneInformation`) trong `session/state`, worker chỉ nhận trong ±14 giờ và nạp vào PL031 lúc agent trả lời lần đầu, khi heartbeat thấy đổi và trước khi stop; worker đặt giờ guest ở lần agent trả lời đầu của mỗi lần chạy và sau mỗi lần guest restart; snapshot giữ `clock`, revert trả lại, clone chép. Không dùng `RealTimeIsUniversal` (Microsoft không có tài liệu, không tới được WinPE) hay giờ của Mac lúc start. Máy Linux trên engine vẫn đếm UTC; đổi múi giờ của Mac không đổi gì trong guest. Sửa luôn lỗi worker crash khi guest đặt giờ ra ngoài 32 bit.
  - Như mọi PC cài từ ISO của Microsoft, WinPE và lần boot đầu của Setup tới bước múi giờ của specialize vẫn chạy ở múi Pacific; file tạo lúc đó lệch đúng hiệu hai múi.
  - Xong khi: host giữ offset của Windows từ agent: trên bản clone của base, `tzutil` đổi múi thì `clock` của bundle thành offset agent báo ngay lúc Windows còn chạy; `IntegrationTests.Windows` từ ISO, bước `clock`: trong Setup (tới lần boot sau khi cài agent) có nhiều nhất một Kernel-General 1 dời đồng hồ quá 60 giây, trước lần boot của first logon, và mọi event từ đó nằm trong khoảng cài theo giờ Mac; stop rồi start với W32Time tắt, lần `clock/set` đầu của agent dời đồng hồ không quá 2,5 giây; `tzutil` đổi sang `SE Asia Standard Time` thì UTC của Windows không đổi, `clock` thành 25.200, restart trong cùng lần chạy và start lại sau stop vẫn không quá 2,5 giây; clone của base stop rồi start không quá 2,5 giây; Ubuntu trên engine đọc RTC lệch giờ Mac không quá 10 giây.
  - Kết quả ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)): Windows 11 26H2 trên Arm không ghi RTC, nên host giữ offset agent báo (GetDynamicTimeZoneInformation) và nạp vào PL031 cùng `clock` của bundle. Lần chạy từ ISO trên a918fa0: Setup chạy 2 lần boot, đồng hồ dời một lần -25200 s (rundll32) ở boot 1; bước `clock` qua: khởi động lạnh lệch UTC 0,32 s, `tzutil` sang SE Asia thì `clock` của bundle theo ngay (sai dưới 0,0001 s), restart trong cùng lần chạy lệch 0,91 s, stop giữ 25200, start lại lệch 0,94 s, đổi về UTC thì về 0. Lần chạy base qua mọi bước trừ `disk`, kể cả `snapshot-revert` với kiểm tra đồng hồ và `servicing-stop`; `disk` hỏng y như vậy trên app main trong cùng lượt (host bận). Ubuntu trên engine: RTC lệch -0,83 s so với đồng hồ Mac. Máy dừng qua lúc đổi DST sẽ lệch một giờ cho tới lần agent trả lời đầu.
- [x] **FX-27** (P1, M) Worker của một lần tạo máy có thể sống lâu hơn lần tạo đó ([ADR-0063](adr/0063-a-creations-worker-ends-with-its-creation.md)):
  - Sau `make windows-base`, worker cài base còn chạy 3 giờ 20 phút, ngồi không, không giữ file: Setup tự tắt máy là stop từ guest, và cửa sổ ở lại với Start vì osmatesd tả máy đang cài như máy từ spec file; không gì start base nên không gì kết thúc nó. Sau lần chạy từ ISO mà test cắt `vm create` ở 3600 giây, worker vẫn chạy guest của lần tạo đã xóa ở 126% CPU, giữ disk, ISO và đĩa trả lời của bundle đã vào trash. Cả hai chỉ hết khi bị SIGTERM. PPID 1 là bình thường: mọi worker do launchd mở.
  - Nguyên nhân trong code: không đường nào chờ worker của lần tạo thoát (xong, hỏng, hủy, xóa), nên `vm delete` một lần tạo trả về và bỏ bundle trước khi worker thoát; daemon restart nhận lại mọi worker rejoin, kể cả của lần tạo đã xóa hay đã hỏng, và không thấy worker nào không rejoin; worker cài macOS không rejoin, còn worker khác thử lại mãi khi không còn daemon nào; worker chết trước khi check in thì lần tạo chờ tới hết timeout.
  - Xong khi: worker của lần tạo kết thúc khi lần tạo xong, hỏng, bị hủy hay bị xóa, và `vm create`, job của nó, Control-C và `vm delete` chỉ trả về sau khi tiến trình worker đã thoát (máy tắt ngay, không hỏi guest; worker còn chạy 10 giây sau khi máy dừng thì bị force quit), trong lúc đó lần tạo hiện "Stopping the installation"; daemon restart chỉ nhận lại worker cài đặt mà lần tạo còn sống, còn lại từ chối và worker tắt máy rồi thoát; worker không rejoin mà còn giữ bundle của lần tạo thì bị force quit khi daemon hết 60 giây chờ; worker cài đặt không về được daemon nào trong 60 giây thì tắt máy rồi thoát. `IntegrationTests.Library` (daemon restart rồi xóa, Control-C, gỡ daemon giữa lúc cài, worker bị dừng qua một lần restart) không còn `OSMatesWorker --machine <id>` khi lệnh trả về hay khi hết hạn; bước `install` của `IntegrationTests.Windows` từ ISO, cũng là bước `make windows-base` chạy, không để lại worker nào khi `vm create` trả về.
  - Cùng FX-29 ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)): kết thúc lần tạo dùng chung yêu cầu `powerOff` và force quit của `vm stop --force`, không chờ Windows servicing. Worker bị force quit trả lời SIGTERM bằng cách tắt máy trong 10 giây, còn chạy sau 15 giây thì bị SIGKILL.
- [ ] **FX-28** (P1, M) Flush của guest trên engine chờ `F_FULLFSYNC` của cả image lâu: với tải ghi WriteThrough của suite Windows, flush của guest chờ 1 đến 4,5 giây, và `F_FULLFSYNC` của engine lên image mất từ 1 giây trở lên 9 đến 16 lần mỗi phút khi không có snapshot, clone hay trash nào, image 760.000 extent hay đã compact còn 32.713; một file không chung khối, sync sau mỗi 1 MiB bên cạnh, chỉ tới mức đó tối đa 4 lần mỗi phút ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md), đo trong FX-21). Không làm gì trong FX-21.
  - Xong khi: so với các chế độ đồng bộ của Virtualization.framework (`VZDiskImageSynchronizationMode` full, fsync, none) và thiết kế dưới [ADR-0046](adr/0046-hypervisor-disk-io.md) xem flush của engine có rẻ hơn được mà không mất độ bền không (như gộp các flush đến cùng lúc, hay chỉ `F_FULLFSYNC` khi guest đòi), quyết định ghi vào ADR; nếu đổi thì đo lại tải của suite: số lần sync image từ 1 giây trở lên mỗi phút và lần ghi lâu nhất của guest, trước và sau.
- [x] **FX-29** (P0, L) `vm stop` làm hỏng Windows đang cài bản cập nhật: ngày 2026-10-16 worker cắt điện ở grace 30 giây khi Windows đang servicing lúc shutdown cho KB5127648 (Windows Modules Installer giữ preshutdown, poqexec 19%), transaction NTFS còn mở, bộ file boot lẫn hai build, Windows lặp PHASE1_INITIALIZATION_FAILED (0x32) mỗi 20 giây mà không hiện gì vì answer file đặt `IgnoreAllFailures` và `recoveryenabled Off` (ADR-0029). Sửa: Windows trên engine đã nhận `power/off` của agent, hay màn hình đang hiện việc cập nhật (đọc bằng Vision, cả khi stop chỉ bấm nút nguồn), thì hết grace không bị cắt điện; worker chờ khi guest còn ghi đĩa hay phần trăm còn tăng, chỉ cắt sau 10 phút không tiến triển hay sau 2 giờ, và không cắt khi host giữ máy; `vm info`, events, cửa sổ và thư viện báo 'Windows is installing updates' kèm phần trăm. Tắt ngay chỉ khi force: `vm stop --force`, `vm_stop` `force`, Force Stop của cửa sổ và của thư viện, có cảnh báo (luồng FX-02 của fx-host). Quit của worker và logout Mac bị từ chối khi đang chờ Windows; máy ephemeral và revert vẫn shutdown như thường và chỉ bị force sau mốc cũ của ADR-0049; xóa creation thì tắt máy ngay theo FX-27. Engine báo mỗi lần restart kèm frame cuối của Windows; 5 lần liền, mỗi lần boot dưới 3 phút khi agent chưa trả lời hay màn hình có stop code, thì worker tắt máy, báo `failed` với số lần và stop code. Máy mới đặt `bootstatuspolicy DisplayBootFailures` và để Windows RE bật nếu probe cho qua. macOS và Linux giữ luật cũ ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)).
  - Xong khi: bước `servicing-stop` của `IntegrationTests.Windows`, từ ISO và từ base, cài bản cập nhật tích lũy đã pin bằng DISM rồi `vm stop`: sau 35 giây máy vẫn `stopping` với chi tiết 'Windows is installing updates', OSMates không cắt điện, Windows tự tắt trong 60 phút, boot lại có UBR của bản pin, không có Kernel-Power 41 hay EventLog 6008, lần `vm stop` sau đó dưới 28 giây; `vm stop --force` tắt ngay; bước `restart-loop`: clone tắt `stornvme` với `IgnoreAllFailures` và `recoveryenabled Off` bị worker dừng trong 6 phút sau 5 lần restart, `vm info` nêu số lần và stop code, events nêu INACCESSIBLE_BOOT_DEVICE (0x7B); trên clone của base, tái hiện sự cố (force lúc 15% trở lên) thì lần start sau không lặp im lặng. Nếu probe qua: clone chỉ tắt `stornvme` với cài đặt mới vào Windows RE thay vì lặp, và revert hai lần liền snapshot chụp 30 giây sau đăng nhập, hai lần restart sạch và hai lần force trong 2 phút sau đăng nhập vẫn boot Windows. Nếu probe trượt: answer file giữ cặp cũ, ADR ghi số đo, và tiêu chí Windows RE chỉ còn lần dừng vòng lặp ở trên.
  - Kết quả ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)): `servicing-stop` qua ở lần chạy base và lần chạy ISO trên cây cuối: lần dừng báo 'Windows is installing updates' 7% đến 30%, không bị cắt, Windows tự tắt trong 3 phút, boot ở 26300.9711 không có Kernel-Power 41, lần dừng sau 12 đến 14 giây. Clone bị force lúc 24% đến 27%: Startup Repair của Windows RE bỏ bản cập nhật dở ('Abort pending update installations') rồi tắt máy, lần start sau boot Windows; bước chấp nhận nhánh này. `restart-loop`: clone thứ nhất dừng sau 5 lần restart với INACCESSIBLE_BOOT_DEVICE (0x7B), clone thứ hai vào Windows RE và `--force` tắt trong 1 giây. Probe qua nên máy mới dùng `DisplayBootFailures` và để Windows RE bật. Shut Down của cửa sổ di chuột trước khi bấm để bật màn hình và báo 'Did Not Shut Down' khi Windows không tắt; worker bắt SIGTERM của Force Quit. Còn lại: không có agent, Windows nhận nút nguồn mà không hiện màn hình cập nhật vẫn bị cắt ở 30 giây (README và help chỉ hứa cho trường hợp có agent hay màn hình cập nhật); BitLocker với Windows RE chưa đo vì protection còn tắt.
- [x] **FX-30** (P1, S) `vm scroll` không cuộn được máy macOS trên Virtualization.framework: 36 nấc, kể cả sau `vm move`, không cuộn gì trong System Settings (thấy khi chụp ảnh cho website ngày 2026-10-17). Theo code, `InputSynthesizer` gửi cho mọi guest cách đổi của Linux, 12 dòng mỗi nấc và dòng âm để cuộn xuống, trái với điểm 5 của ADR-0011: guest macOS có trackpad Mac và natural scrolling mặc định cuộn xuống với dòng dương, nên 36 nấc thành 432 dòng cuộn lên. Sự kiện cuộn còn không có cửa sổ và mang vị trí con trỏ của Mac thay cho điểm cần cuộn. Sửa ([ADR-0067](adr/0067-scrolls-follow-the-guests-pointing-device.md)): guest macOS nhận một dòng mỗi nấc, cuộn xuống là dòng dương; Linux giữ 12 dòng mỗi nấc; phần lẻ của một dòng thành một dòng; cuộn lớn đi thành nhiều wheel vừa với guest (Linux nhiều nhất 272 nấc một wheel, vì 1000 nấc trong một wheel tràn 16 bit và cuộn ngược); sự kiện cuộn là sự kiện của cửa sổ máy tại điểm của nó, như click. Test cài macOS từ `OSMATES_MACOS_IPSW=latest` (osmatesd tải image mới nhất Mac chạy được vào cache một lần, khoảng 27 GB, bản cài thêm khoảng 27 GiB). osmatesd tra image mới nhất trong một process riêng: khi launchd đã tắt installation service mà Virtualization.framework mở cho một process, mọi lần tra sau trong process đó đều lỗi VZErrorDomain 10001 ([ADR-0068](adr/0068-the-newest-restore-image-is-looked-up-in-a-process-of-its-own.md)).
  - Xong khi: `vm scroll` và `scroll` của MCP (theo nấc và theo pixel) cuộn được Finder và System Settings của máy macOS theo hai chiều dọc và ngang, đúng chiều: danh sách của Finder xuống rồi lên và 1000 nấc tới cuối danh sách, column view của Finder sang trái rồi sang phải, một mục của System Settings xuống rồi lên, và một vùng cuộn ngang của System Settings sang phải rồi sang trái; bước cuộn của `IntegrationTests.MacOS` fail trên main và qua với bản sửa; `IntegrationTests.DisplayControl` vẫn qua, cuộn trên Linux ra cùng giá trị `REL_WHEEL` và con trỏ nằm ở điểm cuộn.
  - Kết quả ([ADR-0067](adr/0067-scrolls-follow-the-guests-pointing-device.md), [ADR-0068](adr/0068-the-newest-restore-image-is-looked-up-in-a-process-of-its-own.md)): trên macOS 27.0.1 (26A434) cài từ `latest`, bước cuộn của `IntegrationTests.MacOS` fail trên main (danh sách Finder không cuộn, `vm scroll --dy 1000` làm worker crash trong HID của framework) và qua với bản sửa: danh sách Finder xuống, lên và 1000 nấc tới cuối, column view sang trái rồi sang phải, Privacy & Security xuống rồi lên, hàng của Wallpaper sang phải rồi sang trái, qua `vm scroll` và `input_actions` theo nấc và theo pixel. 1, 3 và 10 dòng cuộn danh sách 10,5, 29,5 và 100,6 pt; 20 trên 20 lần cuộn ngay sau khi di chuột đều trúng điểm. `IntegrationTests.DisplayControl` qua 9/9; 1000 nấc trên Linux ra `REL_WHEEL` -272 ba lần rồi -184 (main tràn thành +91). Chưa đo: con trỏ thật của Mac nằm ngoài cửa sổ máy, và chiều cuộn khi tắt natural scrolling của host.
- [x] **FX-31** (P0, S) Lần đầu khởi động một bản clone Windows có agent cũ hơn build: Windows tự restart (User32 1074 'Upgrade (Planned)') giữa lúc agent tự cập nhật, runner ghi 'did not say why' và từ chối agent cho tới khi worker khởi động lại.
  - Xong khi: cập nhật bị restart cắt ngang được gửi lại sau khi boot, có test, và ba lần chạy base liên tiếp qua `agent` và `first-desktop`.
  - Kết quả ([ADR-0040](adr/0040-guest-agent-updates-itself.md) điểm 8, 9 và 10): agent cũ trả lời sau `update/apply` mà không nêu lỗi thì runner gửi lại cập nhật trong 3 phút, chỉ hỏng khi agent nêu lỗi hay hết giờ. `install` của Windows không ghi 'A system shutdown is in progress' (1115) làm lỗi, không thoát khi agent cũ còn chạy, và đặt lại agent cũ. Khác thiết kế: host không nhận tín hiệu restart (engine reset hay boot time) mà suy ra từ build cũ trả lời sau `update/apply` không nêu lỗi (điểm 9), và `install` của agent cũng đổi (1115). Restart lúc `install` chạy trong khi một handle giữ file agent cũ: 067b3da từ chối agent, bản này cập nhật xong sau khi boot trong 13 đến 20 giây. Ba lần chạy base liên tiếp trên clone mới của `winbase-409f8a5`, agent 6893db37 cũ hơn build, đều qua `first-desktop` và `agent`, lần thứ ba qua mọi bước; lần chạy từ ISO qua cả 41 bước.
- [x] **FX-32** (P0, S) Worker của máy Windows crash ngày 2026-10-18 khi Edge hiện một trang web bận: `EXC_BAD_ACCESS` (SIGBUS) ở stack guard của thread chạy queue của GPU, build Debug của main e9552ed.
  - Kết quả ([ADR-0048](adr/0048-the-machine-window.md) điểm 17): stack có 16.553 frame chứ không phải 41, report gộp 8.262 cặp thunk lặp lại. `MachineDisplay` giữ handler đánh thức view trần trong `Mutex`, mỗi `withLock` bọc nó thêm hai reabstraction thunk 32 byte, cả Debug lẫn Release, nên mỗi lần đánh thức tốn thêm 64 byte: 16.524 frame thunk chiếm 528.768 trên 536.576 byte stack của thread GCD. Handler của display và của ramfb giờ nằm trong một struct, độ sâu không đổi; `MachineDisplayTests.wakesTheViewAtTheSameStackDepthFrameAfterFrame` trên main thấy 35 frame rồi 2.033 sau 1.000 lần đánh thức.
- [x] **FX-33** (P0, M) `vm type --method keys`, và `auto` vốn chọn keys cho ASCII, làm hỏng chuỗi dài trên Windows của engine: 92 ký tự của một mã OAuth tới Notepad thành 94, mất phần đầu, 36 ký tự cuối lặp lại, hai lần như nhau; `--method paste` tới đúng.
  - Kết quả: xHCI hoàn tất TD của endpoint interrupt ngay khi guest gõ doorbell, nên Windows, gửi lại TD từ chính interrupt vừa xong, nhận cả 262 report trong một interrupt; chuỗi tới Notepad khớp với hàng 100 sự kiện của keyboard class bị ghi đè (suy từ số report, chưa xác nhận trong Windows); có từ xHCI đầu tiên (ADR-0020), không do FX-23, và `vm key` nhiều phím, kéo, cuộn của tablet cũng vậy. Nay mỗi endpoint interrupt chỉ chuyển một TD mỗi service interval theo đồng hồ guest (1 ms), action chỉ xong khi guest lấy hết report, input chờ chỗ trong hàng 1024 thay vì bỏ ([ADR-0059](adr/0059-usb-remote-wakeup.md)). `XHCITests.typesALongTextOneReportPerInterval` ra đúng chuỗi Notepad trên main và qua sau khi sửa. Trên clone của `winbase-409f8a5`: chuỗi 92 ký tự tới Notepad, main hỏng 3/8 lần thành cùng chuỗi 94 ký tự, bản sửa đúng 10/10; 200 phím `vm key` đúng; 1000 ký tự tới một ô WinForms, hook bàn phím low-level thấy 2996/2996 sự kiện đúng thứ tự và ô nhận đủ 1000, main thì hook thấy 2951 với phím sai và ô nhận 1890; các bước `click`, `keyboard-layouts`, `keyboard-wake`, `keyboard-bugcheck` qua. 1000 ký tự tới Notepad vẫn thiếu, là FX-35.
- [x] **FX-34** (P1, S) Máy Windows trên engine (vmnet shared, NetKVM, MTU 1500) bị ECONNRESET ở mọi kết nối TCP có lần gửi đầu đầy một segment 1460 byte: `tls.connect` của Node 24 tới platform.claude.com, claude.ai và api.anthropic.com với X25519MLKEM768 (ClientHello khoảng 1,8 KB) hỏng 4/4, với X25519 thì được, từ Mac thì được; `-NlMtuBytes 1400` trong guest thì được (2026-10-18).
  - Kết quả ([ADR-0042](adr/0042-virtio-net.md)): không phải lỗi của engine. Frame 1514 byte ra link đúng byte và checksum với mọi offload gửi, theo cách NetKVM và Linux xếp descriptor (`VirtioNetTests.sendsFullFramesWhole`, pass cả trên main). Probe ghi thẳng vào vmnet, với mọi tổ hợp key: segment TCP trong gói IP trên 1492 byte mất sau host, 1492 thì qua, không ICMP nào về, và Cloudflare reset khi segment sau tới trước. TCP của chính Mac cũng vậy (Node tới one.one.one.one ECONNRESET 4/4, X25519 thì được); tới 160.79.104.10 (cả ba host) Mac chỉ được nhờ route đã học MTU 1492, và NAT của vmnet không báo MTU đó cho guest.
- [x] **FX-35** (P1, S) Notepad của Windows 11 mất phím khi `vm type --method keys` gõ chuỗi dài ở một report mỗi ms: 1000 ký tự tới Notepad còn 946 đến 983, mất cả phím (từng chuỗi 1 đến 11) và Shift sai ở khoảng 30% ký tự, kể cả khi gõ từng 100 ký tự hay 20 ký tự cách 0,5 giây; hook bàn phím low-level của Windows thấy đủ mọi sự kiện đúng thứ tự, và một ô WinForms nhận đủ, nên phím mất trong Notepad (FX-33, 2026-10-19). Gộp FX-01.
  - Cách sửa: bàn phím đổi trạng thái một lần mỗi `InputAction.keyInterval` (10 ms) trên cả hai engine, cho agent và cho người, theo lịch: mỗi lần đổi có slot cách slot trước một key interval và không sớm hơn lúc đó, nên độ trễ của guest hay của main thread không cộng dồn; engine còn chờ guest lấy report trước, kể cả khi guest đang đọc bàn phím mà ngừng lấy giữa chừng (bị giữ, bận), Virtualization.framework không để hai lần đổi chung một vòng run loop; ký tự liền nhau cần Shift chỉ nhấn Shift một lần; mỗi request và mỗi lệnh MCP gõ tối đa 30 giây, từ chối trước khi gõ; `auto` paste chuỗi dài hơn, `vm type --method keys` gửi từng phần; trên engine guest lấy phím chậm thì dừng gõ sau 5/4 thời gian đó cộng 2 giây.
  - Xong khi: `vm type` và `type_text` của MCP gõ đúng 1000 ký tự tới Notepad của Windows 11 trên engine, bốn lần liền mỗi đường, mỗi lần dưới 30 giây, ở bước `typing` của `IntegrationTests.Windows` trên clone của base, bước này tắt Spell check của Notepad trên clone trước khi gõ; nhịp gõ và số đo của Notepad ghi trong ADR; chuỗi ngắn không chậm hơn rõ: chuỗi 20 ký tự gõ xong dưới 0,7 giây, thời gian trước và sau ghi trong ADR; reader chậm của test guest Linux báo SYN_DROPPED ở nhịp cũ và không báo ở nhịp mới; Ubuntu trên engine nhận dòng 950 ký tự đủ phím xuống và lên, đúng thứ tự.
  - Kết quả ([ADR-0066](adr/0066-keys-at-a-measured-pace.md)): phím mất trong Notepad là do Spell check của Notepad, bật sẵn; tắt Spell check thì Notepad nhận đủ ở mọi nhịp đã đo, kể cả 1 ms, còn bật thì không nhịp nào tới 30 ms đúng mọi lần (ở 10 ms mất 0 đến 2 phím trên 1000), và 30 ms đưa 1000 ký tự lên khoảng 77 giây, quá giới hạn 30 giây. Vì vậy bước `typing` tắt Spell check của Notepad trên clone rồi mới gõ. Trên clone của `winbase-dd8add0`, bước `typing` qua 8/8 ba lần trên host rảnh (load không quá 8), mỗi lần gõ 24,95 đến 25,30 giây; build của main cũng qua bước này khi tắt Spell check (6,1 đến 7,6 giây), nên bằng chứng main hỏng là reader chậm của test guest Linux (main: 39 SYN_DROPPED, thiếu phím, 1,9 giây; nay không có, 20,2 giây) và số đo Notepad với thiết lập mặc định. Chuỗi 20 ký tự: 0,52 và 0,60 giây (main 0,15 và 0,16). Ubuntu trên engine và máy Ubuntu 26.04.1 của library nhận đủ phím xuống và lên, đúng thứ tự.
- [x] **FX-40** (P1, S) Suite Windows chạy nhiều máy Windows cùng lúc trên Mac 24 GiB, 12 core của chủ dự án: `restart-loop` chạy từng clone của nó cạnh máy của lượt chạy, `servicing-stop` cài bản cập nhật trên máy đó và một clone cùng lúc, `desktop-run`, `clone`, `disk-clone-boot`, `disk-desktop-run` boot một bản sao cạnh nó; mỗi clone của base 8 GiB, 4 vCPU. Ngày 2026-10-22 có lúc bốn máy Windows của suite cùng chạy, swap lên 10,4/11,2 GB và việc của chủ dự án trên Mac bị lag. Luật của chủ dự án: mỗi lúc một VM.
  - Xong khi: trong một lượt chạy base của mọi bước có start máy khác, một sampler thấy nhiều nhất một OSMatesWorker đang chạy ở mọi lúc, trừ ngoại lệ ADR-0055 nêu kèm lý do.
  - Kết quả ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md) điểm 11, [ADR-0060](adr/0060-stops-wait-for-windows-servicing.md) điểm 11): trước khi start một máy của lượt chạy và khi một bước xong, runner chờ tối đa 30 giây cho các máy khác của lượt chạy dừng; máy nào còn chạy thì bước fail và lượt chạy dừng, bước để máy lại bị nêu tên. `desktop-run`, `clone`, `restart-loop`, `servicing-stop` tắt máy trước khi máy khác start. Chỉ `disk-clone-boot` và `disk-desktop-run` chạy hai máy, vì phép kiểm của chúng là lần ghi của máy trong lúc bản sao boot (FX-21); bảng bước ghi lý do và lượt chạy in ra. Bản sao vẫn 8 GiB: không lệnh nào đổi bộ nhớ của máy. Phần `osmates run --desktop` lúc máy ghi mà FX-19 cần nay ở `disk-desktop-run`; `clone` vẫn clone và xóa clone lúc máy ghi. Ngày 2026-10-22, ba lượt chạy base trên clone của `winbase-dd8add0` qua mọi bước start máy khác, sampler mỗi giây: một OSMatesWorker chạy ở mọi lúc, trừ 38 giây của `disk-clone-boot` và 2 phút 7 giây của `disk-desktop-run` (hai máy chưa dừng: 38 giây và 2 phút 3 giây); code và app của main cùng lần giữ lane có hai máy chạy 63 giây ở `desktop-run`, 6 phút 40 giây ở `restart-loop`, 82 giây ở `clone`. Cái giá: `desktop-run` và `restart-loop` để máy dừng, nên bước sau mỗi bước start máy thêm một lần, dưới 20 giây tới agent, cộng đăng nhập nếu bước cần desktop; `servicing-stop` cài bản cập nhật trên clone sau máy, thêm DISM của clone (7 phút theo ADR-0060) vào bước, cả bước 24 phút 57 giây ở lượt ngày 22. Lần start đầu của clone làm Windows khởi động lại một lần, sau khi agent đã trả lời lần đầu ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md) điểm 1): 15 đến 20 giây sau, có lần trước cả màn hình đăng nhập. Ở các lượt ngày 22 và 23, việc đó cắt lần copy bản cập nhật vào clone, kể cả khi đã chờ màn hình đăng nhập, nên `servicing-stop` chờ lần khởi động lại đó và agent trả lời rồi mới copy. Ngày 2026-10-23 `desktop-run` qua với phép kiểm cuối bước. Lần copy vào clone sau lần khởi động lại chưa được kiểm trên guest: host bận (load tới 110, đĩa còn 32 đến 60 GB, image đĩa 147.000 đến 160.000 mảnh) làm DISM của máy không xong ở một lượt, và lần copy vào máy và vào clone dừng ở 15% và 21%, không có lần khởi động lại nào, vì agent không trả lời kịp; lượt ISO ở bước Integrate chạy `servicing-stop` trên code cuối. Ngày 2026-10-24, trên cây rebase lên d4e4916 và base `make windows-base` làm lại từ cây đó (26 thiết bị): mọi bước start máy khác qua, trừ `servicing-stop`; `disk-clone-delete` qua ở lần chạy thứ hai (lần đầu, load 26 giảm về 7, thùng rác trống sau 305 giây, quá 300 giây cho phép); sampler mỗi giây thấy một OSMatesWorker chạy máy ở mọi lúc, trừ 43 giây của `disk-clone-boot` và 100 giây của `disk-desktop-run`. Ở `servicing-stop` phần của máy qua (lần dừng sau đó 17 giây), nhưng lần start đầu của clone không nạp driver đĩa của Windows trong 1 phút `--wait agent` cho, nên lần copy sau lần khởi động lại vẫn chưa được kiểm. Nguyên nhân: lần start đầu của một clone lấy lúc Windows đang chạy có lúc đứng ở Windows Boot Manager từ 58 giây tới khoảng 2 phút (màn hình logo TianoCore, một vCPU bận), quá 1 phút của `--wait agent`; code của main cũng hỏng như vậy ở `servicing-stop` ngày 23 và ở bản sao của máy đang chạy mà `desktop-run`, `disk-clone-boot` boot ở các lượt trước. Probe 6 vòng trên clone mới của base, mỗi lúc một máy: 1/6 clone lấy lúc máy chạy đứng 58 giây như vậy (agent sau 67 giây), 5/6 có agent sau 13 đến 16 giây; 6/6 clone của cùng máy đó khi đã dừng có agent sau 14 đến 15 giây. Vì vậy `servicing-stop` dừng máy rồi mới clone, sau đó start máy lại; `clone`, `disk-clone-boot`, `disk-desktop-run` vẫn boot clone lấy lúc máy chạy nên vẫn có thể gặp lần chờ này. Sau thay đổi đó, cùng ngày 2026-10-24, `servicing-stop` qua một mình ở lượt base trong 30 phút 41 giây, load 5 tới 17: clone start sau lần dừng cuối của máy, agent trả lời 11 giây sau start, lần copy bản cập nhật vào clone sau lần khởi động lại đầu của nó xong; sampler mỗi giây thấy một OSMatesWorker ở mọi lúc, swap tối đa 7,8 GB, bộ nhớ trống thấp nhất 26%.
- [ ] **FX-41** (P2, S) Lần đăng nhập đầu của Windows chạy `shutdown /s` cả khi một lệnh trước nó trong `FirstLogonCommands` lỗi (driver, WinFsp, agent), nên lần tạo máy coi Setup đã xong và máy thiếu bước đó vào thư viện; cần shutdown chỉ khi mọi bước qua, và lần tạo hỏng khi không ([ADR-0072](adr/0072-guest-side-faults.md)).

## 5. Chân trời

Sau 1.0, theo thứ tự giá trị ước lượng:

- [ ] **HZ-02** Chế độ liền mạch cho app Windows: agent gửi danh sách và vị trí cửa sổ, host dựng từng cửa sổ.
  - Spike WG-13 ở M3 quyết có làm không.
- [ ] **HZ-01** Nested virtualization (EL2) trên M3 trở lên với `hv_vm_config_set_el2_enabled`:
  - Mở WSL2, container Linux trong Windows, Hyper-V, VBS/HVCI, Windows Sandbox.
  - Cần spike vì có báo lỗi timer vGIC ở EL2 (FB21649319).
- [ ] **HZ-03** MCP qua Streamable HTTP:
  - Bắt đầu ở loopback với bearer token, kiểm Origin.
  - Sau đó qua mạng, với OAuth 2.1, PRM và CIMD.
  - Cho agent trên máy khác và harness đám mây.
- [ ] **HZ-04** Remote target:
  - Máy x64 trên đám mây chạy cùng agent, dùng chung `exec`, `files`, `screenshot`.
  - Dành cho thứ Arm không làm được: driver x64, AVX-512, D3D12 phần cứng, WindowsAgentArena.
- [ ] **HZ-05** Tính năng cho đội nhóm, làm ngay sau 1.0:
  - Image vàng dùng chung, hồ sơ chính sách tập trung.
  - Configuration profile cho MDM (tắt share, bắt egress), SSO, SCIM, xuất audit.
  - Không chia sẻ máy macOS giữa nhiều người dùng.
- [ ] **HZ-06** Android arm64 (AOSP) trên engine riêng với thiết bị virtio, để test app. Không có Google Play.
- [ ] **HZ-07** Camera UVC từ AVFoundation cho Windows, khóa FIDO/passkey ảo qua USB HID, Bluetooth qua dongle USB.
- [ ] **HZ-08** Agent nhúng trong app (ACP client chạy agent của chính người dùng, như Xcode 27); trợ lý thiết lập bằng Foundation Models.
- [ ] **HZ-09** Bản MAS "Lite": chỉ khi bỏ được vmnet, license key, ghi cấu hình agent tự động, mọi thành phần GPL.
- [ ] **HZ-10** Nhiều màn hình, HDR, màn hình 5K Retina cho Windows.
- [ ] **HZ-11** Thu dữ liệu huấn luyện và eval: ghi trajectory (video, input, a11y tree) như AgentNet, chạy song song nhiều clone.
- [ ] **HZ-12** Windows Server và FreeBSD trên engine, nếu có nhu cầu.
- [ ] **HZ-13** API mới của macOS 28 (tháng 6 năm 2027) và hết Rosetta diện rộng: theo dõi và lập kế hoạch lại.
- [ ] **HZ-14** Host Linux:
  - Engine trên KVM cho guest Linux và Windows. Dùng lại device model (NVMe, xHCI, virtio, TPM), agent, MCP, CLI.
  - Không có guest macOS: SLA của Apple chỉ cho chạy trên phần cứng Apple, và chỉ Virtualization.framework chạy được.
  - Thứ tự: CLI và MCP headless trước, GUI native (GTK) sau.
  - Giữ từ bây giờ: device model chỉ nhận bộ nhớ (`GuestMemory`) và interrupt qua closure, không gọi `hv_*`.
    - Hiện NVMe, xHCI, virtio, USB và TPM đã như vậy. Chỉ `HypervisorMachine`, `VirtualCPU`, `InterruptController` và `Flash` gọi Hypervisor.framework.
- [ ] **HZ-15** Xem và điều khiển máy từ iPhone, iPad hay Mac khác cho người: cùng luồng màn hình và input với cửa sổ máy, có xác thực, qua mạng của người dùng.
  - Làm sau HZ-03 và WE-08.

## 6. Không làm

- SPI private của VZ cho input, scrape `CALayer`.
- Sửa file của Apple trong bundle máy macOS, như auxiliary storage, để vượt lỗi cài hay cập nhật.
- Đăng ký hay xin thêm gì ngoài tài khoản Apple Developer và MoR: entitlement phải chờ Apple duyệt, ID của PCI-SIG, T10 hay registry USB, chứng chỉ EV, Partner Center, chương trình ký code cho agent Windows.
- Hackintosh để vượt giới hạn 2 macOS VM.
- Shim Metal trong guest, D3DMetal và GPTK (license phi thương mại).
- `LabConfig Bypass*`, `BypassNRO` hay mọi cách cho Setup bỏ qua kiểm tra.
- Dùng code có license không tương thích với MIT.
- Windows trên iPad (Hypervisor không public trên iPadOS), giả lập x86 toàn hệ thống.
- Kích hoạt Windows hộ người dùng.
- Engine container hay API container tương thích, kể cả dùng từ trong guest: OSMates là app máy ảo.
- Tool MCP chạy lệnh hay script trên chính Mac: agent chỉ chạy lệnh trong guest.
- Windows trên Virtualization.framework qua thiết lập không có tài liệu: Windows chạy trên engine riêng.
- Exception entitlement của App Sandbox cho USB: worker không chạy trong sandbox.
- Host Windows, Mac Intel hay macOS dưới 27; host khác chỉ có HZ-14 (Linux).
- App Linux thành cửa sổ Mac riêng: máy Linux hiện là server; xét lại sau LX-03 và kết quả WG-13.
- Gộp nhiều Mac hay lái máy ở xa trước 1.0 (HZ-03, HZ-04).
- App Android trước 1.0 (HZ-06).
- Game có anti-cheat kernel; game DX12 trước GP-02; render scale bằng MetalFX khi chưa có 3D.
- Giữ trạng thái phiên cho tool trên host khi harness của agent chạy trong máy: việc của harness, phía máy có AG-15 và UI-09; xem lại sau beta.
- Làm mới CA trong image tải về: guest cập nhật trust store qua OS của nó, image tải về có kiểm chữ ký; xem lại sau.
- Backend Hermes bỏ qua lời nhắc lệnh nguy hiểm của Hermes: AG-25 giữ lời nhắc.
- Gắn FX-17 với IPA granule 4 KiB: engine tạo VM bằng `hv_vm_create(nil)`, không đặt granule đó.
- Vá kernel của guest cho lỗi của Virtualization.framework khi guest ghi vào MMIO không map: OSMates dùng kernel của distro.
- License theo Mac, bán trong gói thuê bao nhiều app hay qua đại lý, gói free cho công ty: license theo user qua MoR (RL-03), không chương trình nào.

