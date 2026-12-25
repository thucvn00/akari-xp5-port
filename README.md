# Xperia 5 (Android 11 / Kumano) -> Xperia XZ2 (`akari` / Tama) Gaming Port Workspace

Workspace kỹ thuật đầy đủ để port ROM Stock **Sony Xperia 5 (`J8210` - Android 11 `55.2.A.4.332`)** sang **Sony Xperia XZ2 (`akari` - `H8216` / `SOV37` - Android 10 `52.1.A.3.49`)**, tối ưu cho **gaming trên 4GB RAM**, giữ **Camera Motion Eye 19MP + 960fps**, **DVS (Rung sinh động)**, **Side Sense / cửa sổ nổi (18:9)**, tích hợp bộ fix **VoLTE (`patches/volte/`)**, và loại bỏ hoàn toàn **CinemaPro**, **GameEnhancer**, **SomcGameEnhancerService**.

---

## 1. Kiến trúc Port (Tama `sdm845` + Kumano `sm8150`)

Vì khác hoàn toàn SoC (**Snapdragon 845** vs **Snapdragon 855**), toàn bộ lớp phần cứng cấp thấp **bắt buộc giữ nguyên của XZ2**:

| Phân vùng | Nguồn | Dung lượng GPT đo thực tế trên XZ2 (`LUN0`) | Ghi chú an toàn |
| :--- | :--- | :--- | :--- |
| `boot_a/b` | **XZ2 (`akari`) Kernel 4.9 build mới** | `67,108,864` bytes (`64 MiB`) | Build qua GitHub Actions bật eBPF/cgroupv2/FUSE/ZRAM/BBR |
| `vendor_a/b` | **XZ2 Stock Android 10 (`52.1.A.3.49`)** | `1,073,741,824` bytes (`1024 MiB`) | **CẤM** dùng `vendor` của XP5 (`sm8150`) |
| `oem_a/b` | **XZ2 Stock Android 10 (`~60.19 MiB .sin`)** | `419,430,400` bytes (`400 MiB`) | **CẤM** ghi đè bằng `oem` `0.78 MiB` của XP5 |
| `dtbo` / `modem` / `dsp` | **XZ2 Stock Android 10** | `dtbo`: `8 MiB` | Giữ nguyên của `akari` |
| `system_a/b` | **Xperia 5 Android 11 đã port & shrink** | **`4,227,858,432` bytes (`4032 MiB`)** | GPT XP5 là **`4,362,076,160` bytes (`4160 MiB`) — lớn hơn XZ2 `128 MiB`**, bắt buộc debloat + shrink! |

---

## 2. Ma trận 7 rào cản Android 10 -> 11 đặc thù của Sony & cách xử lý

| # | Nhóm rủi ro | Nguyên nhân trên `akari` vs `bahamut` | Thành phần xử lý trong Workspace |
| :-: | :--- | :--- | :--- |
| **1** | **Partition size & `oem`** | GPT `system` XP5 (`4160 MiB`) lớn hơn XZ2 (`4032 MiB`) **+128 MiB**; `oem` XZ2 (`~60 MiB`) chứa carrier/VoLTE/Tama overlay trong khi `oem` XP5 chỉ `~0.78 MiB`. | `scripts/check_partitions_and_oem.sh`, `config/debloat_list.txt`, `scripts/build_port_system.sh` (tự động shrink + chặn cứng `ALLOW_OEM_OVERWRITE=0` & vượt `SYSTEM_MAX_BYTES`). |
| **2** | **Kernel 4.9 cho Android 11** | Kernel stock 4.9 Android 10 có thể thiếu `eBPF`/`cgroup v2` (lỗi `netd`/mạng), `FUSE` (lỗi Scoped Storage/load game), `PSI`, `ZRAM lz4/zstd`, `TCP BBR`, hoặc còn debug overhead gây tụt FPS. | `.github/workflows/build-kernel.yml` + `scripts/gh_kernel_build.sh` (bật đầy đủ Kconfig A11/gaming, giữ `PSTORE/RAMOOPS`, tắt debug overhead, hỗ trợ repack `boot.img`). |
| **3** | **FBE / `userdata` / Keymaster** | Lệch `vold` / `Keymaster` giữa A10 vendor và A11 system dễ gây reboot vào recovery hoặc lỗi khóa màn hình/vân tay. | `scripts/build_port_system.sh` kiểm tra `fstab*` (`fileencryption`/`forceencrypt`/`encryptable`), hỗ trợ profile `FBE_BRINGUP_DISABLE=1` tạo file bring-up tách biệt trong `out/fstab_bringup/` kèm cảnh báo rủi ro PIN/vân tay. |
| **4** | **Audio, RIL/IMS & Bluetooth** | XP5 dùng Dolby Atmos gọi xuống Audio HAL Kumano dễ làm crash `audioserver` trên Tama; RIL/IMS A11 dễ lệch `modem`/`oem` A10. | `DISABLE_XP5_DOLBY_ATMOS=1` gỡ Dolby XP5 (giữ DSEE HX/ClearAudio+/LDAC), quét `audio_policy_configuration.xml` + `libldac`, nạp `patches/volte/manifest.json` (có backup & `--rollback-volte`). |
| **5** | **Thermal / Qnovo / Sensors** | Đường dẫn `sysfs` nhiệt/sạc giữa Kumano và Tama khác nhau gây sạc chậm, nóng hoặc hạ xung sớm khi chơi game. | Audit `vendor` thermal/Qnovo + preset kiểm soát nhiệt độ gaming tại `patches/thermal/akari_gaming_thermal.conf` (giữ ngưỡng an toàn pin 44–48°C) + script đọc `sysfs` thực tế trên máy. |
| **6** | **21:9 -> 18:9 & Early-boot debug** | XP5 là `2520x1080` (21:9 OLED), XZ2 là `2160x1080` (18:9 LCD); treo logo Sony trước khi `adbd` chạy không thể kéo `logcat` thường. | Vá `ro.sf.lcd_density` (`480`/`440`), rà overlay 21:9, bỏ OLED-only (`SomcAmbientDisplay`/`SomcCreatorMode`), bật `PSTORE/RAMOOPS` trong kernel + `scripts/collect_early_boot_logs.sh`. |
| **7** | **Play Integrity & SELinux** | Bring-up thường phải dùng `permissive`, nhưng game anti-cheat/ngân hàng yêu cầu `enforcing` và `file_contexts` chuẩn. | Tách rõ biến `SELINUX_MODE` (`permissive` chỉ cho bring-up) + kiểm tra `plat_sepolicy.cil`/`plat_file_contexts`/VoLTE context trong `scripts/verify_port.sh` + checklist đưa về `enforcing` bên dưới. |

---

## 3. Cấu trúc Workspace

```text
.
├── README.md
├── .github/workflows/build-kernel.yml       # Workflow build Kernel 4.9 akari (A11 + Gaming)
├── config/
│   ├── port.env                             # Biến cấu hình chính (akari, GPT bytes, DPI, ZRAM, GH repo)
│   └── debloat_list.txt                     # Danh sách xóa (CinemaPro, GameEnhancer, telemetry, bloat)
├── patches/
│   ├── volte/
│   │   ├── manifest.json                    # Quy tắc nạp file fix VoLTE + props + SELinux context
│   │   └── README.md                        # Hướng dẫn đặt file, backup/rollback & check SELinux
│   └── thermal/
│       └── akari_gaming_thermal.conf        # Mẫu preset thermal gaming kiểm soát cho Tama sdm845
├── scripts/
│   ├── unpack_sony.sh                       # Giải nén .ftf/.sin/sparse .ext4 + đọc GPT LUN0
│   ├── check_partitions_and_oem.sh          # Đo dung lượng system thực tế & chặn ghi đè oem
│   ├── gh_kernel_build.sh                   # Gọi GitHub Actions qua `gh` CLI + repack boot.img
│   ├── build_port_system.sh                 # Ghép system, thay Camera XZ2, áp VoLTE, debloat & shrink
│   ├── verify_port.sh                       # Quét readelf -d, privapp XML, vết bloat, oem, sepolicy
│   └── collect_early_boot_logs.sh           # Kéo pstore/ramoops, last_kmsg, dmesg, radio/crash logcat
└── logs/                                    # Tự động lưu log mọi lần chạy
```

---

## 4. Điều kiện tiên quyết (Linux / WSL2)

- Chạy các script `.sh` trong **Linux hoặc WSL2** (ext4 + SELinux xattr không hoạt động trên NTFS trực tiếp; khuyến nghị copy/chạy thư mục `work/` trên filesystem ext4 của WSL như `~/port-akari` hoặc đảm bảo kernel WSL hỗ trợ loop device).
- Công cụ cần có trong `PATH` (script sẽ tự kiểm tra và báo rõ nếu thiếu):
  - Giải nén Sony: `unsin`, `simg2img`, `unzip` (nếu dùng `.ftf`)
  - Xử lý ext4 & kiểm tra: `e2fsprogs` (`dumpe2fs`, `e2fsck`, `resize2fs`), `attr` (`setfattr`/`getfattr`), `binutils` (`readelf`), `python3`
  - Kernel & thiết bị: `gh` (GitHub CLI đã `gh auth login`), `adb`, `fastboot`, và `magiskboot` (nếu dùng `--repack-boot`)
- Trước khi chạy `gh_kernel_build.sh`, điền thật các biến `GH_WORKFLOW_REPO`, `KERNEL_REPO_URL`, `KERNEL_BRANCH`, `KERNEL_DEFCONFIG` trong `config/port.env`.
- Đặt file fix VoLTE bạn đã có vào `patches/volte/files/` theo hướng dẫn trong `patches/volte/README.md`.

---

## 5. Thứ tự chạy kiểm tra trước khi Flash

Mọi script đều hỗ trợ `--dry-run` để kiểm tra an toàn trước khi chạy thật.

```bash
# 1. Giải nén firmware XZ2 & Xperia 5 (.sin/.ftf -> raw .img) và đọc GPT LUN0
bash scripts/unpack_sony.sh --dry-run
bash scripts/unpack_sony.sh

# 2. Kiểm tra ngưỡng GPT system (4032 MiB) & xác nhận chặn ghi đè oem
bash scripts/check_partitions_and_oem.sh

# 3. Build Kernel 4.9 akari trên GitHub Actions qua gh CLI (tùy chọn --selinux-permissive lúc bring-up)
bash scripts/gh_kernel_build.sh --dry-run
bash scripts/gh_kernel_build.sh --repack-boot

# 4. Xây dựng & shrink out/system_ported.img (giữ Camera XZ2, nạp VoLTE, xóa CinemaPro/GameEnhancer)
bash scripts/build_port_system.sh --dry-run
sudo bash scripts/build_port_system.sh

# 5. Quét xác minh trước khi flash (readelf .so, privapp XML, vết bloat, OEM guard, sepolicy)
sudo bash scripts/verify_port.sh
```

### Quy trình Flash thử nghiệm (KHÔNG flash `vendor`/`oem`/`modem` của Xperia 5!)
1. Đảm bảo XZ2 đã ở nền **Stock Android 10 `52.1.A.3.49`** (hoặc flash lại stock bằng `newflasher` để chuẩn `vendor`/`oem`/`modem`).
2. Vào Fastboot (giữ Volume Up + cắm USB):
   ```bash
   fastboot --disable-verity --disable-verification flash vbmeta_a work/unpacked/xz2/vbmeta.img
   fastboot --disable-verity --disable-verification flash vbmeta_b work/unpacked/xz2/vbmeta.img
   fastboot flash boot_a out/boot_akari_ported.img
   fastboot flash system_a out/system_ported.img
   fastboot -w
   fastboot reboot
   ```
3. Nếu treo logo Sony, khởi động ngay vào Recovery và chạy:
   ```bash
   bash scripts/collect_early_boot_logs.sh --mode recovery
   ```

---

## 6. Checklist đưa SELinux từ `permissive` (Bring-up) về `enforcing` (Gaming / Play Integrity)

1. Boot lần đầu bằng kernel `--selinux-permissive` để vào được màn hình chính và test đủ: Wi-Fi, 4G/VoLTE, Camera 19MP/960fps, DVS, loa/mic/LDAC, vân tay, sạc.
2. Thu thập toàn bộ từ chối SELinux:
   ```bash
   bash scripts/collect_early_boot_logs.sh --mode booted
   ```
   Kiểm tra file `logs/device_diag_<timestamp>/avc_denials.txt`.
3. Tạo rule tối thiểu bằng `audit2allow` (tuyệt đối không mở rộng rule bừa bãi cho `untrusted_app` hay `init`), ghép vào `plat_sepolicy.cil` / `vendor` sepolicy overlay.
4. Đổi `SELINUX_MODE="enforcing"` trong `config/port.env`, build lại kernel không có cờ permissive (`bash scripts/gh_kernel_build.sh --selinux-enforcing --repack-boot`), chạy lại `verify_port.sh` và kiểm tra `adb shell getenforce` trả về `Enforcing`.
5. Xác nhận `avc_denials.txt` không còn lỗi chặn Camera/Audio/IMS/DVS, sau đó mới kiểm tra Play Integrity và test game anti-cheat.
