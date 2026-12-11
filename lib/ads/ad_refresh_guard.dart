import 'package:flutter/widgets.dart';

/// Đếm số lần load lỗi liên tiếp của một vị trí quảng cáo:
/// đủ [maxFailures] lần thì ngưng reload trong [cooldown], sau đó đếm lại từ đầu.
class AdFailureBackoff {
  static const int maxFailures = 3;
  static const Duration cooldown = Duration(seconds: 30);

  /// bù sai số giữa Timer và DateTime.now()
  static const Duration _tolerance = Duration(milliseconds: 500);

  int _failures = 0;
  DateTime? _until;

  bool get isCoolingDown => _until != null && DateTime.now().isBefore(_until!.subtract(_tolerance));

  void onFailure() {
    // request gửi trước đó trả lỗi trong lúc đang nghỉ -> không tính thêm
    if (isCoolingDown) return;
    _failures++;
    if (_failures >= maxFailures) {
      _failures = 0;
      _until = DateTime.now().add(cooldown);
    }
  }

  /// load thành công hoặc app chủ động yêu cầu load lại
  void reset() {
    _failures = 0;
    _until = null;
  }
}

/// App không ở background và màn chứa quảng cáo đang ở trên cùng
/// (không bị màn khác, dialog hay bottom sheet đè lên).
bool isAdRouteActive(BuildContext context) {
  final state = WidgetsBinding.instance.lifecycleState;
  if (state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.detached) {
    return false;
  }
  return ModalRoute.of(context)?.isCurrent ?? true;
}

/// Vùng trống khi chưa có quảng cáo. Widget 0px luôn bị coi là không hiển thị
/// nên phải giữ lại 1px thì mới biết lúc nào được phép load lại.
Widget adEmptyPlaceholder({required bool canReload}) {
  return canReload ? const SizedBox(width: 1, height: 1) : const SizedBox.shrink();
}
