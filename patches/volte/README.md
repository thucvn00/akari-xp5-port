# VoLTE / IMS Patch Integration (`patches/volte/`)

Thư mục này quản lý toàn bộ file fix VoLTE/IMS cho bản port **Xperia 5 (A11) -> Xperia XZ2 (`akari` - H8216/SOV37)** theo nguyên tắc **không ghi đè phân vùng `oem` gốc của XZ2**.

## 1. Cấu trúc thư mục cần chuẩn bị
Đặt các file fix VoLTE bạn đã có vào `patches/volte/files/` khớp với trường `source` trong [manifest.json](manifest.json):

```text
patches/volte/
├── manifest.json
├── README.md
└── files/
    ├── system_ext/
    │   ├── priv-app/ims/ims.apk
    │   ├── framework/qti-telephony-common.jar
    │   ├── framework/ims-ext-common.jar
    │   ├── lib64/libimscamera_jni.so
    │   ├── lib64/libimsmedia_jni.so
    │   └── etc/permissions/privapp-permissions-volte-akari.xml
    └── product/
        └── overlay/CarrierConfigVolteAkariOverlay.apk
```

> **Lưu ý:**
> - Các entry mặc định có `"required": false` để script vẫn chạy được khi bạn chỉ có một phần file. Nếu file nào bắt buộc phải có cho nhà mạng của bạn, hãy đổi `"required": true` trong `manifest.json`.
> - Nếu file fix của bạn là gói MBN (Qualcomm Modem Config) dành cho `vendor`/`oem`, **KHÔNG** ghi đè `oem` của XZ2 bằng `oem` của Xperia 5. Hãy giữ nguyên `oem` XZ2 (`~60 MiB`) và chỉ nạp MBN bằng công cụ PDC/EFS hoặc kiểm tra qua `oem/modem-config/` trên máy đã boot.

## 2. Quy tắc áp dụng & Backup/Rollback
Khi chạy `scripts/build_port_system.sh`:
1. Đọc `patches/volte/manifest.json` bằng `jq` (hoặc Python3 fallback).
2. Kiểm tra chính sách `allow_oem_overwrite=false` — từ chối mọi `target` trỏ vào `oem/`.
3. Backup toàn bộ file gốc bị ghi đè vào `work/backups/volte_<timestamp>/` kèm bản đồ rollback (`rollback_map.tsv`).
4. Chép file, đặt `chmod`/`chown`, gắn nhãn SELinux (`setfattr -n security.selinux` / kiểm tra khớp `file_contexts`).
5. Ghi các thuộc tính `props` trong manifest vào `system/build.prop` (chỉ cập nhật, không trùng key).

### Rollback nhanh trên ảnh staged
```bash
bash scripts/build_port_system.sh --rollback-volte work/backups/volte_<timestamp>
```

## 3. Kiểm tra SELinux Context sau khi chép & sau khi boot
- **Trước khi flash** (trong `scripts/verify_port.sh`): đối chiếu `selinux_context` khai báo trong `manifest.json` với `file_contexts` của `system_ported.img`.
- **Sau khi boot trên thiết bị (ADB root):**
```bash
adb shell ls -Z /system/system_ext/priv-app/ims/ims.apk
adb shell ls -Z /system/system_ext/lib64/libims*.so
adb shell logcat -b radio -d | grep -iE "ims|volte|qcril|selinux|avc"
```
Nếu xuất hiện `avc: denied` liên quan đến `ims` / `qti_init_shell` / `radio`, không được mở rộng quyền toàn cục — hãy gom đúng rule thiếu vào bộ patch `sepolicy` (Rào cản #7).
