import 'api_error.dart';
import 'punch_option.dart';

/// Business rejection `422 attendance_punch_not_allowed`: the requested
/// movement does not follow the daily attendance sequence.
class PunchNotAllowed {
  const PunchNotAllowed({
    required this.type,
    required this.message,
    this.lastRegisteredAt,
    this.options = const [],
    this.userName = '',
    this.employeeNumber,
  });

  final String type;
  final String message;
  final String? lastRegisteredAt;
  final List<PunchOption> options;

  /// Name of the collaborator the kiosk identified, when the server sends it.
  final String userName;

  /// Employee number of that collaborator, when known. For the keypad flow the
  /// typed number is used as fallback, so an older backend still shows it.
  final String? employeeNumber;

  /// Whether the dialog can show the "persona detectada" block at all.
  bool get hasPerson =>
      userName.isNotEmpty || (employeeNumber?.isNotEmpty ?? false);

  static const String fallbackMessage =
      'Ese registro ya se realizó o no está disponible en este momento.';
  static const String hint = 'Selecciona otro tipo de registro para continuar.';

  String get title => lastRegisteredAt != null
      ? 'Ese registro ya se realizó'
      : 'No se pudo registrar ese movimiento';

  /// The rejected option, so the dialog can show its label.
  PunchOption? get rejectedOption {
    for (final option in options) {
      if (option.type == type) return option;
    }

    return null;
  }

  String get typeLabel => rejectedOption?.label ?? '';

  /// Same rule as the web kiosk: do not repeat the hint when the server
  /// message already tells the collaborator to pick another type.
  bool get showsHint => !message.toLowerCase().contains('selecciona otro');

  factory PunchNotAllowed.fromApiError(
    ApiError error, {
    String? employeeNumber,
  }) {
    final data = error.responseData ?? const <String, dynamic>{};
    final options = PunchOption.listFromJson(data['options']);
    final type = '${data['type'] ?? ''}';

    PunchOption? rejected;
    for (final option in options) {
      if (option.type == type) {
        rejected = option;
        break;
      }
    }

    return PunchNotAllowed(
      type: type,
      message: _text(data['message']) ?? error.message,
      lastRegisteredAt:
          _text(data['last_registered_at']) ?? rejected?.lastRegisteredAt,
      options: options,
      userName: _personName(data) ?? '',
      employeeNumber: _text(data['employee_number']) ?? _text(employeeNumber),
    );
  }

  /// Used when the collaborator taps a disabled type: the server would answer
  /// exactly the same, so the kiosk shows it without spending a request.
  factory PunchNotAllowed.fromOption(
    PunchOption option, {
    required List<PunchOption> options,
  }) {
    return PunchNotAllowed(
      type: option.type,
      message: option.reason ?? fallbackMessage,
      lastRegisteredAt: option.lastRegisteredAt,
      options: options,
    );
  }

  /// Keeps the collaborator identified by the previous rejection.
  ///
  /// Tapping a dimmed type re-opens this dialog from the options alone, and by
  /// then the kiosk no longer remembers who it was: the identified person is
  /// carried over so the header keeps showing them.
  PunchNotAllowed withPerson(PunchNotAllowed? previous) {
    if (hasPerson || previous == null) return this;

    return PunchNotAllowed(
      type: type,
      message: message,
      lastRegisteredAt: lastRegisteredAt,
      options: options,
      userName: previous.userName,
      employeeNumber: previous.employeeNumber,
    );
  }

  static String? _text(dynamic value) {
    if (value == null) return null;

    final text = '$value';

    return text.isEmpty ? null : text;
  }

  /// Name of the identified collaborator. Accepts the flat key the API sends
  /// and the nested shape (`user.name`) an older payload may use.
  static String? _personName(Map<String, dynamic> data) {
    final user = data['user'];
    final nested = data['data'];

    return _text(data['user_name']) ??
        (user is Map ? _text(user['name']) : null) ??
        (nested is Map ? _text(nested['user_name']) : null);
  }
}
