# Chớp

Ứng dụng iOS (iOS 17.0+) ghép loạt ảnh chụp liên tục (Burst) hoặc ảnh rời thành video chuyển động mượt 60fps bằng Optical Flow + Metal Compute và mã hóa phần cứng HEVC Display P3 — xử lý 100% trên máy, không cần mạng, không phụ thuộc thư viện ngoài.

## Tính năng v1.0
- Hiển thị trực tiếp các loạt chụp liên tục (Burst) kèm số lượng ảnh thật bên trong và hỗ trợ chọn ảnh rời theo thứ tự (`PHPickerViewController`).
- Sắp xếp ảnh chính xác đến phần lẻ của giây qua EXIF (`SubsecTimeOriginal` + múi giờ `OffsetTimeOriginal`).
- Xem trước 60fps qua `MTKView` với thanh cắt đầu–cuối (Trim & Scrub), chỉnh Tốc độ (`0.5×`, `1×`, `2×`, `4×`), Kiểu lặp (`Xuôi`, `Boomerang`, `Ngược`), Làm mượt, Tỉ lệ (`Gốc`, `9:16`, `1:1`, `16:9`, `4:3`) và Chất lượng (`Chuẩn 1080p`, `Cao 4K`, `Tối đa 4K 10-bit`).
- Dây chuyền xuất phân đoạn 25 ảnh + khóa GPU an toàn khi thoát app xuống nền, tự động nối tiếp không nén (`AVAssetExportPresetPassthrough`) khi quay lại app.
- Lưu video giữ nguyên ngày giờ chụp gốc, hỗ trợ lưu vào Tệp/Chia sẻ nếu chưa cấp quyền ghi Ảnh.
- Tích hợp sẵn bài đo hiệu năng & đỉnh RAM (`phys_footprint`) với 200 ảnh 48MP ngay trong **Cài đặt**.

## Quy trình build file `.ipa` từ Windows qua GitHub Actions
1. Push mã nguồn lên nhánh `main` (hoặc tạo tag `v1.0.0`) trên GitHub.
2. Mở tab **Actions** trên GitHub, chọn workflow **Build Chop Unsigned IPA**.
3. Đợi job `Test & Build Unsigned IPA` chạy xanh (tự sinh `.xcodeproj` bằng XcodeGen, chạy toàn bộ Unit Test trên Simulator và đóng gói `Chop-unsigned.ipa`).
4. Tải file **Chop-unsigned-ipa** ở mục **Artifacts** (hoặc trong mục **Releases** nếu push tag `v*`).

## Hướng dẫn cài lên iPhone từ Windows (không cần máy Mac)
1. Trên Windows, tải và cài **iTunes** và **iCloud** bản cài đặt trực tiếp từ trang chủ Apple (không dùng bản từ Microsoft Store vì thiếu driver USB kết nối iPhone).
2. Tải phần mềm **Sideloadly** (hoặc **SideStore**) cho Windows. Cắm cáp iPhone vào máy tính và bấm **Tin cậy (Trust)** trên màn hình iPhone.
3. Trên iPhone, vào **Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển (Developer Mode)** → bật lên và khởi động lại máy.
4. Giải nén lấy file `Chop-unsigned.ipa`, kéo thả vào Sideloadly, nhập Apple ID miễn phí của bạn rồi bấm **Start**.
5. Sau khi cài xong lần đầu, vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** và chọn **Tin cậy** chứng chỉ nhà phát triển của Apple ID đó.
6. Chứng chỉ của Apple ID miễn phí có hiệu lực 7 ngày; hãy bật **Wi-Fi Sideloading / Auto Refresh** trong Sideloadly (hoặc dùng SideStore) để tự động gia hạn qua Wi-Fi mà không mất dữ liệu hay cài đặt trong app.
