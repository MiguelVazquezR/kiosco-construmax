import 'dart:async';

import 'package:flutter/foundation.dart';

import '../config/kiosk_config.dart';
import '../data/kiosk_api.dart';
import '../data/models/api_error.dart';
import '../data/models/device_identity.dart';
import '../data/models/gps_fix.dart';
import '../data/models/kiosk_context.dart';
import '../data/models/punch_not_allowed.dart';
import '../data/models/punch_option.dart';
import '../data/models/punch_result.dart';
import '../services/camera_service.dart';
import '../services/device_identity_service.dart';
import '../services/location_service.dart';
import '../services/photo_encoder.dart';

/// `checking → ready → (punch flow) → ready`, with `unreachable` as the only
/// blocker (§6 of the specification).
enum KioskStatus { checking, ready, unreachable }

/// State machine and punch flow of the single kiosk screen.
class KioskController extends ChangeNotifier {
  KioskController({
    required this.api,
    required this.identityService,
    required this.locationService,
    required this.cameraFactory,
    this.timings = const KioskTimings(),
  });

  final KioskApi api;
  final DeviceIdentityService identityService;
  final LocationService locationService;
  final FaceCameraFactory cameraFactory;
  final KioskTimings timings;

  static const String verifyingMessage = 'Verificando conexión…';
  static const String unreachableTitle = 'No se pudo conectar con el servidor.';
  static const String unreachableHint = 'Verifica la red del dispositivo.';
  static const String locationErrorMessage =
      'No se pudo obtener la ubicación del dispositivo. Activa la ubicación e intenta de nuevo.';
  static const String clockDriftMessage =
      'La fecha y hora del dispositivo no son correctas. Pide al administrador que las ajustes.';
  static const String cameraUnavailableMessage =
      'No se pudo abrir la cámara. Pide ayuda al administrador.';
  static const String cameraFailedMessage =
      'No se pudo tomar la fotografía. Intenta de nuevo.';
  static const String emptyEmployeeNumberMessage =
      'Escribe tu número de empleado.';
  static const String selectTypeMessage =
      'Selecciona el tipo de fichaje para continuar.';
  static const String personalNotice =
      'El registro es personal e individual. No registres la asistencia de otra persona.';
  static const String faceHint =
      'Colócate de frente a la cámara, con buena iluminación.';
  static const String faceNotConfiguredMessage =
      'El reconocimiento facial aún no está configurado en el servidor. Pide ayuda al administrador.';
  static const String locationDisabledMessage =
      'La ubicación está desactivada. Actívala para registrar tu fichaje.';
  static const String locationEnableAction = 'Activar';
  static const String locationEnablingAction = 'Activando…';

  KioskStatus _status = KioskStatus.checking;
  KioskContext? _context;
  DeviceIdentity _identity = DeviceIdentity.unknown;
  PunchType? _selectedType;
  IdentificationMethod? _method;
  String _employeeNumber = '';
  String? _error;
  PunchResult? _lastResult;
  List<PunchOption> _options = const [];
  PunchNotAllowed? _punchNotAllowed;

  /// Last rejection the dialog showed. Kept after "Elegir otro registro" so a
  /// dimmed tile can still name the collaborator the punch belonged to.
  PunchNotAllowed? _lastRejection;
  FaceCamera? _camera;
  bool _cameraReady = false;
  bool _isLocating = false;
  bool _isSubmitting = false;
  bool _isEnablingLocation = false;
  bool _clockDriftWarning = false;
  bool _locationPermissionMissing = false;
  bool _disposed = false;

  Timer? _pingTimer;
  Timer? _bootstrapTimer;
  Timer? _retryTimer;
  Timer? _overlayTimer;

  KioskStatus get status => _status;
  KioskContext? get context => _context;
  DeviceIdentity get identity => _identity;
  PunchType? get selectedType => _selectedType;
  IdentificationMethod? get method => _method;
  String get employeeNumber => _employeeNumber;
  String? get errorMessage => _error;
  PunchResult? get lastResult => _lastResult;

  /// Daily sequence reported by the server (§3.3 / §3.5).
  List<PunchOption> get options => _options;

  /// Set while the "already registered" dialog is on screen (§6.3).
  PunchNotAllowed? get punchNotAllowed => _punchNotAllowed;

  /// Collaborator the last rejection identified. It outlives the dialog, so the
  /// step-1 header can still name who is being registered after "Elegir otro
  /// registro" (§6.5).
  PunchNotAllowed? get identifiedPerson => _lastRejection;
  FaceCamera? get camera => _camera;
  bool get cameraReady => _cameraReady;
  bool get isLocating => _isLocating;
  bool get isSubmitting => _isSubmitting;
  bool get isEnablingLocation => _isEnablingLocation;
  bool get clockDriftWarning => _clockDriftWarning;
  bool get locationPermissionMissing => _locationPermissionMissing;

  /// True while the kiosk waits for a punch type / method ("En espera").
  bool get isWaiting => _method == null && _selectedType == null;

  String get deviceName => _context?.deviceName ?? 'Tablet Android';
  String? get deviceLocation => _context?.deviceLocation;
  String get appName => _context?.appName ?? 'Construmax';

  List<PunchType> get punchTypes => _context?.punchTypes ?? const [];

  /// The face option is always offered, exactly like the web kiosk: the
  /// `faceRecognitionEnabled` flag only tells whether the biometric provider
  /// is ready, so the collaborator still sees the method (with a warning)
  /// instead of being locked to the employee number.
  bool get faceAvailable => _context != null;
  bool get faceConfigured => _context?.faceRecognitionEnabled ?? false;
  bool get employeeNumberEnabled => _context?.employeeNumberEnabled ?? false;

  /// `ping` + `bootstrap`, then the kiosk is ready. Called on start-up, on
  /// every automatic retry and from the `unreachable` view.
  Future<void> start() async {
    _retryTimer?.cancel();
    _stopRuntimeTimers();
    _status = KioskStatus.checking;
    _error = null;
    _punchNotAllowed = null;
    _lastRejection = null;
    _options = const [];
    _notify();

    try {
      _identity = await identityService.load();
      final ping = await api.ping();
      _checkClockDrift(ping.serverTime);

      final context = await api.bootstrap(_identity);
      _context = context;
      _checkClockDrift(context.serverTime ?? ping.serverTime);
      await _refreshLocationState();
      if (_disposed) return;

      _status = KioskStatus.ready;
      _scheduleRuntimeTimers();
    } on ApiError catch (error) {
      if (_disposed) return;
      _status = KioskStatus.unreachable;
      _error = error.message;
      _scheduleRetry();
    } catch (_) {
      if (_disposed) return;
      _status = KioskStatus.unreachable;
      _error = ApiError.unreachableMessage;
      _scheduleRetry();
    }

    _notify();
  }

  Future<void> retry() => start();

  /// Re-reads the location state: used on start-up and when the app resumes
  /// (the operator comes back from the OS settings screen).
  Future<void> refreshLocationState() async {
    await _refreshLocationState();
    _notify();
  }

  /// Action behind the "Activar" link of the location banner. Turns the OS
  /// location switch on (opens the system screen) or asks for the permission,
  /// falling back to the app settings after a permanent denial.
  Future<void> enableLocation() async {
    if (_isEnablingLocation || _isSubmitting) return;

    _isEnablingLocation = true;
    _notify();

    try {
      if (!await locationService.isServiceEnabled()) {
        await locationService.openLocationSettings();
      } else {
        var granted = await locationService.hasPermission();
        if (!granted) granted = await locationService.requestPermission();
        if (!granted) await locationService.openAppSettings();
      }
    } catch (_) {
      // The OS refused to open the settings screen; the banner stays visible.
    }

    await _refreshLocationState();
    _isEnablingLocation = false;
    _notify();
  }

  Future<void> _refreshLocationState() async {
    try {
      final granted = await locationService.hasPermission();
      final serviceEnabled = await locationService.isServiceEnabled();
      _locationPermissionMissing = !granted || !serviceEnabled;
    } catch (_) {
      _locationPermissionMissing = true;
    }
  }

  void selectType(PunchType type) {
    if (_isSubmitting) return;
    _selectedType = type;
    _error = null;
    _notify();
  }

  /// "Cambiar tipo": back to the type selector and the waiting view.
  Future<void> clearType() async {
    if (_isSubmitting) return;
    _selectedType = null;
    await _clearIdentification();
    _error = null;
    _notify();
  }

  Future<void> selectMethod(IdentificationMethod method) async {
    if (_isSubmitting) return;
    if (_selectedType == null) {
      _error = selectTypeMessage;
      _notify();
      return;
    }

    _method = method;
    _employeeNumber = '';
    _error = null;
    _notify();

    if (method == IdentificationMethod.face) {
      await _openCamera();
    } else {
      await _closeCamera();
    }
  }

  /// Dismisses the camera preview or the keypad and returns to "En espera".
  Future<void> resetToWaiting() async {
    if (_isSubmitting) return;
    await _clearIdentification();
    _error = null;
    _notify();
  }

  void appendKey(String key) {
    if (_isSubmitting) return;
    if (_employeeNumber.length >= 50) return;
    _employeeNumber = '$_employeeNumber$key';
    _error = null;
    _notify();
  }

  void deleteLastKey() {
    if (_isSubmitting || _employeeNumber.isEmpty) return;
    _employeeNumber = _employeeNumber.substring(0, _employeeNumber.length - 1);
    _notify();
  }

  void clearNumber() {
    if (_isSubmitting) return;
    _employeeNumber = '';
    _notify();
  }

  /// Punch by employee number (keypad).
  Future<void> submitEmployeeNumber() async {
    final type = _selectedType;
    if (_isSubmitting || type == null) return;

    final employeeNumber = _employeeNumber.trim();
    if (employeeNumber.isEmpty) {
      _error = emptyEmployeeNumberMessage;
      _notify();
      return;
    }

    await _submitWithLocation(
      (fix) => api.punch(
        employeeNumber: employeeNumber,
        type: type.key,
        location: fix,
        identity: _identity,
      ),
    );
  }

  /// Captures the camera frame and punches by face.
  Future<void> submitFace() async {
    final type = _selectedType;
    final camera = _camera;
    if (_isSubmitting || type == null || camera == null) return;

    _error = null;
    _isSubmitting = true;
    _notify();

    String? photo;
    try {
      photo = await camera.capture();
    } on PhotoEncodingException catch (error) {
      photo = null;
      _error = error.message;
    } catch (_) {
      photo = null;
    }

    if (photo == null) {
      _isSubmitting = false;
      _error ??= cameraFailedMessage;
      _notify();
      return;
    }

    final dataUrl = photo;
    // The lock was taken at the top of this method: it is handed straight to
    // the submit step, so a second tap during the capture cannot send another
    // punch (§5).
    await _runPunch(
      (fix) => api.facePunch(
        type: type.key,
        photo: dataUrl,
        location: fix,
        identity: _identity,
      ),
    );
  }

  /// Hides the success overlay and returns to the waiting view.
  Future<void> dismissSuccess() async {
    _overlayTimer?.cancel();
    _lastResult = null;
    _selectedType = null;
    _options = const [];
    await _clearIdentification();
    _error = null;
    _notify();
  }

  /// Entry point for the keypad: takes the lock and delegates.
  Future<void> _submitWithLocation(
    Future<PunchResult> Function(GpsFix fix) send,
  ) async {
    if (_isSubmitting) return;

    _isSubmitting = true;
    await _runPunch(send);
  }

  /// Sends the punch with a GPS fix. The caller must already hold
  /// `_isSubmitting`, so a double tap can never send two punches.
  Future<void> _runPunch(Future<PunchResult> Function(GpsFix fix) send) async {
    _isLocating = true;
    _error = null;
    _notify();

    try {
      final fix = await locationService.currentFix(
        timeout: timings.locationTimeout,
      );
      _isLocating = false;
      _notify();

      if (fix == null) {
        _isSubmitting = false;
        _locationPermissionMissing = true;
        _error = locationErrorMessage;
        _notify();
        return;
      }

      final result = await send(fix);
      _isSubmitting = false;
      _punchNotAllowed = null;
      _lastRejection = null;
      _lastResult = result;
      if (result.options.isNotEmpty) _options = result.options;
      _notify();

      _startSuccessTimer();
    } on ApiError catch (error) {
      _isSubmitting = false;
      _isLocating = false;

      if (error.isUnreachable) {
        await _goUnreachable(error);
        return;
      }

      if (error.isPunchNotAllowed) {
        await _showPunchNotAllowed(
          PunchNotAllowed.fromApiError(
            error,
            employeeNumber: _employeeNumber.trim(),
          ),
        );
        return;
      }

      _error = _punchErrorMessage(error);
      _notify();
    } catch (_) {
      _isSubmitting = false;
      _isLocating = false;
      _error = cameraFailedMessage;
      _notify();
    }
  }

  void _startSuccessTimer() {
    _overlayTimer?.cancel();
    _overlayTimer = Timer(timings.successOverlayDuration, () {
      _lastResult = null;
      _selectedType = null;
      _options = const [];
      _clearIdentification();
      _notify();
    });
  }

  /// The server rejected the movement: show the dialog and go back to step 1.
  Future<void> _showPunchNotAllowed(PunchNotAllowed rejection) async {
    _overlayTimer?.cancel();
    _lastResult = null;
    _punchNotAllowed = rejection;
    _lastRejection = rejection;
    if (rejection.options.isNotEmpty) _options = rejection.options;
    _selectedType = null;
    _error = null;
    await _clearIdentification();
    _notify();
  }

  /// Button "Elegir otro registro" of the rejection dialog: back to step 1 with
  /// the dimmed types still visible, so the collaborator can see what is left.
  Future<void> dismissPunchNotAllowed() async {
    _punchNotAllowed = null;
    _selectedType = null;
    _error = null;
    await _clearIdentification();
    _notify();
  }

  /// Button "Volver al inicio" of the rejection dialog: restores the pristine
  /// waiting view, dropping the dimmed types the rejected punch left behind.
  Future<void> closePunchNotAllowed() async {
    _punchNotAllowed = null;
    _lastRejection = null;
    _selectedType = null;
    _options = const [];
    _error = null;
    await _clearIdentification();
    _notify();
  }

  /// Button "No registrar nada" of the identified-person bar (§6.5): drops the
  /// collaborator the rejection named and restores the pristine waiting view,
  /// so the next person does not register onto someone else's record.
  Future<void> cancelIdentifiedPerson() async {
    if (_isSubmitting) return;
    await closePunchNotAllowed();
  }

  /// Tapping a disabled punch type: the same dialog the server would return,
  /// without spending a request.
  void showBlockedOption(PunchOption option) {
    if (_isSubmitting) return;

    _punchNotAllowed = PunchNotAllowed.fromOption(
      option,
      options: _options,
    ).withPerson(_lastRejection);
    _selectedType = null;
    _error = null;
    _notify();
  }

  /// Validation keys mapped to their UI slot, most specific first (§5).
  String _punchErrorMessage(ApiError error) {
    const keys = [
      'employee_number',
      'face',
      'photo',
      'user',
      'latitude',
      'longitude',
      // Last resort: only reached when an old backend sends a `422` without
      // `code`, so the reason still shows up in the banner.
      'type',
    ];

    for (final key in keys) {
      final messages = error.fieldErrors[key];
      if (messages != null && messages.isNotEmpty) return messages.first;
    }

    if (error.isThrottled) return ApiError.throttleMessage;
    return error.message;
  }

  Future<void> _goUnreachable(ApiError error) async {
    _status = KioskStatus.unreachable;
    _error = error.message;
    _stopRuntimeTimers();
    await _clearIdentification();
    _scheduleRetry();
    _notify();
  }

  Future<void> _openCamera() async {
    await _closeCamera();
    final camera = cameraFactory.create();
    _camera = camera;
    try {
      await camera.initialize();
    } catch (_) {
      // Reported through the ready check below.
    }
    _cameraReady = camera.isReady;
    if (!_cameraReady) _error = cameraUnavailableMessage;
    _notify();
  }

  Future<void> _closeCamera() async {
    final camera = _camera;
    _camera = null;
    _cameraReady = false;
    try {
      await camera?.dispose();
    } catch (_) {
      // Already released.
    }
  }

  Future<void> _clearIdentification() async {
    _method = null;
    _employeeNumber = '';
    await _closeCamera();
  }

  void _checkClockDrift(DateTime? serverTime) {
    if (serverTime == null) return;
    final drift = serverTime.difference(DateTime.now()).abs();
    _clockDriftWarning = drift > timings.clockDriftTolerance;
  }

  void _scheduleRuntimeTimers() {
    _stopRuntimeTimers();
    _pingTimer = Timer.periodic(timings.pingInterval, (_) => _pingQuietly());
    _bootstrapTimer = Timer.periodic(
      timings.bootstrapInterval,
      (_) => _bootstrapQuietly(),
    );
  }

  void _stopRuntimeTimers() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _bootstrapTimer?.cancel();
    _bootstrapTimer = null;
  }

  void _scheduleRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(timings.unreachableRetryInterval, start);
  }

  Future<void> _pingQuietly() async {
    try {
      final ping = await api.ping();
      _checkClockDrift(ping.serverTime);
      _notify();
    } on ApiError catch (error) {
      if (error.isUnreachable) await _goUnreachable(error);
    } catch (_) {
      await _goUnreachable(ApiError.unreachable());
    }
  }

  Future<void> _bootstrapQuietly() async {
    try {
      _context = await api.bootstrap(_identity);
      _notify();
    } on ApiError catch (error) {
      if (error.isUnreachable) await _goUnreachable(error);
    } catch (_) {
      await _goUnreachable(ApiError.unreachable());
    }
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pingTimer?.cancel();
    _bootstrapTimer?.cancel();
    _retryTimer?.cancel();
    _overlayTimer?.cancel();
    _closeCamera();
    api.close();
    super.dispose();
  }
}
