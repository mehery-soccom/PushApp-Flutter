import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import 'mesend_parsing.dart';
import 'sdk_logging.dart';

const MethodChannel _androidNativeChannel = MethodChannel('mehery_channel');

typedef MeSendNotificationOpenHandler =
    void Function(Map<String, dynamic> payload);

MeSendNotificationOpenHandler? _meSendNotificationOpenHandler;
Map<String, dynamic>? _pendingNotificationOpen;

String _stringifyNotificationUserInfoValue(dynamic value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is num || value is bool) return value.toString();
  try {
    return jsonEncode(value);
  } catch (_) {
    return value.toString();
  }
}

/// Internal hook used by the SDK core to consume opened-notification payloads.
void setMeSendNotificationOpenHandler(MeSendNotificationOpenHandler? handler) {
  _meSendNotificationOpenHandler = handler;
  final pending = _pendingNotificationOpen;
  if (handler != null && pending != null) {
    _pendingNotificationOpen = null;
    handler(pending);
  }
}

Future<void> Function(String url)? meSendHostOpenUrl;

String? _lastOpenedNotificationUrl;
DateTime? _lastOpenedNotificationAt;

Future<void> meSendOpenNotificationClickUrl(String url) async {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return;
  final now = DateTime.now();
  if (_lastOpenedNotificationUrl == trimmed &&
      _lastOpenedNotificationAt != null &&
      now.difference(_lastOpenedNotificationAt!) < const Duration(seconds: 3)) {
    return;
  }
  _lastOpenedNotificationUrl = trimmed;
  _lastOpenedNotificationAt = now;

  final host = meSendHostOpenUrl;
  if (host != null) {
    await host(trimmed);
    return;
  }

  final uri = Uri.tryParse(trimmed);
  if (uri == null || !(uri.hasScheme && (uri.scheme == 'http' || uri.scheme == 'https'))) {
    return;
  }
  if (await canLaunchUrl(uri)) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

void _dispatchNotificationOpen(RemoteMessage message) {
  if (_iosNotificationActionsEnabled && Platform.isIOS) {
    // Read via toMap(): the getter only exists from firebase_messaging 16.4.0.
    final actionId =
        message.toMap()['actionIdentifier']?.toString().trim() ?? '';
    if (actionId == _iosDismissActionIdentifier) {
      return;
    }
    if (actionId.isNotEmpty && actionId != _iosDefaultActionIdentifier) {
      final data = Map<String, dynamic>.from(message.data);
      final action = meSendResolveIosNotificationAction(
        data,
        actionId,
        category: message.category,
      );
      if (action != null) {
        _dispatchIosNotificationAction(action, data);
        return;
      }
      meherySenderLog(
        'iOS CTA $actionId not found in payload or categories — handled as open',
        tag: 'Push|cta',
      );
    }
  }
  _dispatchOpenedPayload(
    Map<String, dynamic>.from(message.data),
    link: message.notification?.android?.link,
  );
}

void _dispatchOpenedPayload(Map<String, dynamic> data, {String? link}) {
  final payload = Map<String, dynamic>.from(data);
  final trimmedLink = link?.trim() ?? '';
  if (trimmedLink.isNotEmpty && !_payloadHasReferrerLink(payload)) {
    payload['link'] = trimmedLink;
  }
  if (!_payloadHasSourceType(payload)) {
    payload['sourceType'] = 'notification';
  }
  final handler = _meSendNotificationOpenHandler;
  if (handler == null) {
    _pendingNotificationOpen = payload;
    return;
  }
  handler(payload);
}

bool _payloadHasSourceType(Map<String, dynamic> payload) {
  for (final key in ['sourceType', 'source_type', 'referrer_type']) {
    final value = payload[key]?.toString().trim() ?? '';
    if (value.isNotEmpty) {
      return true;
    }
  }
  return false;
}

bool _payloadHasReferrerLink(Map<String, dynamic> payload) {
  for (final key in [
    'deeplink',
    'deep_link',
    'deepLink',
    'link',
    'notification_url',
    'notificationUrl',
    'url',
  ]) {
    final value = payload[key]?.toString().trim() ?? '';
    if (value.contains('://')) {
      return true;
    }
  }
  return false;
}

typedef MeSendNotificationActionHandler =
    void Function(MeSendPushAction action, Map<String, dynamic> data);

MeSendNotificationActionHandler? _meSendNotificationActionHandler;
({MeSendPushAction action, Map<String, dynamic> data})?
    _pendingNotificationAction;

/// Internal hook used by the SDK core to consume tray CTA button taps.
void setMeSendNotificationActionHandler(
  MeSendNotificationActionHandler? handler,
) {
  _meSendNotificationActionHandler = handler;
  final pending = _pendingNotificationAction;
  if (handler != null && pending != null) {
    _pendingNotificationAction = null;
    handler(pending.action, pending.data);
  }
}

/// A tray notification CTA button parsed from `title{n}` / `url{n}` /
/// `action{n}` push data.
class MeSendPushAction {
  const MeSendPushAction({
    required this.slot,
    required this.title,
    this.actionId,
    this.url,
  });

  /// Slot key (`action1`, `action2`, …). Template `action{n}` is [actionId]
  /// and is sent as track `data.button_id`.
  final String slot;

  /// Button label shown in the tray.
  final String title;

  /// Value of `action{n}` (for example `PUSHAPP_BUY`), when the payload sets it.
  final String? actionId;

  /// URL opened when the button is tapped.
  final String? url;
}

/// An iOS notification category: the set of action buttons iOS shows for a
/// push whose `aps.category` equals [id].
class MeSendNotificationCategory {
  const MeSendNotificationCategory(this.id, this.actions);

  final String id;
  final List<MeSendNotificationCategoryAction> actions;

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'actions': [for (final action in actions) action.toMap()],
      };
}

/// One button in a [MeSendNotificationCategory].
class MeSendNotificationCategoryAction {
  const MeSendNotificationCategoryAction(this.id, this.title);

  /// Sent back as the tapped action id; must match `action{n}` in the payload.
  final String id;
  final String title;

  Map<String, dynamic> toMap() => <String, dynamic>{'id': id, 'title': title};
}

/// Button groups offered by the Mehery dashboard. Registered on iOS when
/// [MeSendPushNotificationDisplay.ensureInitialized] is called with
/// `iosNotificationActions: true`.
/// iOS notification content extension category for multi-image carousel pushes.
const String meSendIosCarouselNotificationCategory = 'CAROUSEL';

const List<MeSendNotificationCategory> meSendDashboardNotificationCategories = [
  MeSendNotificationCategory(meSendIosCarouselNotificationCategory, []),
  MeSendNotificationCategory('PAY_NOW_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_PAY_NOW', 'Pay Now'),
  ]),
  MeSendNotificationCategory('COMPLETE_NOW_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_COMPLETE_NOW', 'Complete Now'),
  ]),
  MeSendNotificationCategory('CONFIRMATION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_YES', 'Yes'),
    MeSendNotificationCategoryAction('PUSHAPP_NO', 'No'),
  ]),
  MeSendNotificationCategory('RESPONSE_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_ACCEPT', 'Accept'),
    MeSendNotificationCategoryAction('PUSHAPP_REJECT', 'Reject'),
  ]),
  MeSendNotificationCategory('SUBSCRIPTION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_SUB', 'Subscribe'),
    MeSendNotificationCategoryAction('PUSHAPP_UNSUB', 'Unsubscribe'),
  ]),
  MeSendNotificationCategory('TRANSACTION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_BUY', 'Buy'),
    MeSendNotificationCategoryAction('PUSHAPP_SELL', 'Sell'),
  ]),
  MeSendNotificationCategory('CONTENT_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_VIEW', 'View'),
    MeSendNotificationCategoryAction('PUSHAPP_ADD', 'Add'),
  ]),
  MeSendNotificationCategory('CHECKOUT_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_CART', 'Cart'),
    MeSendNotificationCategoryAction('PUSHAPP_PAY', 'Pay'),
  ]),
  MeSendNotificationCategory('FORM_ACTION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_SAVE', 'Save'),
    MeSendNotificationCategoryAction('PUSHAPP_SUBMIT', 'Submit'),
  ]),
  MeSendNotificationCategory('DESTRUCTIVE_ACTION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_CANCEL', 'Cancel'),
    MeSendNotificationCategoryAction('PUSHAPP_DELETE', 'Delete'),
  ]),
  MeSendNotificationCategory('CONTACT_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_CALL', 'Call'),
    MeSendNotificationCategoryAction('PUSHAPP_EMAIL', 'Email'),
  ]),
  MeSendNotificationCategory('THREE_TRANSACTION_CATEGORY', [
    MeSendNotificationCategoryAction('PUSHAPP_BUY', 'Buy'),
    MeSendNotificationCategoryAction('PUSHAPP_SELL', 'Sell'),
    MeSendNotificationCategoryAction('PUSHAPP_LATER', 'Later'),
  ]),
];

const String _iosDefaultActionIdentifier =
    'com.apple.UNNotificationDefaultActionIdentifier';
const String _iosDismissActionIdentifier =
    'com.apple.UNNotificationDismissActionIdentifier';
const MethodChannel _iosNotificationsChannel =
    MethodChannel('mehery_sender/ios_notifications');

bool _iosNotificationActionsEnabled = false;

/// Resolves the iOS button tapped as [actionId] to a [MeSendPushAction].
///
/// Payload `title{n}` / `action{n}` / `url{n}` win. Otherwise the button is
/// looked up in [meSendDashboardNotificationCategories] (preferring
/// [category]), taking its URL from `url{n}` by button position.
MeSendPushAction? meSendResolveIosNotificationAction(
  Map<String, dynamic> data,
  String actionId, {
  String? category,
}) {
  for (final action in MeSendDataPushPayload._parseActions(data)) {
    if (action.slot == actionId || action.actionId == actionId) {
      return action;
    }
  }

  final requested = category?.trim() ?? '';
  final ordered = [
    ...meSendDashboardNotificationCategories.where((c) => c.id == requested),
    ...meSendDashboardNotificationCategories.where((c) => c.id != requested),
  ];
  for (final candidate in ordered) {
    final index = candidate.actions.indexWhere((a) => a.id == actionId);
    if (index < 0) {
      continue;
    }
    final slot = 'action${index + 1}';
    final url = data['url${index + 1}']?.toString().trim() ?? '';
    return MeSendPushAction(
      slot: slot,
      title: candidate.actions[index].title,
      actionId: actionId,
      url: url.isEmpty ? null : url,
    );
  }
  return null;
}

void _dispatchIosNotificationAction(
  MeSendPushAction action,
  Map<String, dynamic> data,
) {
  meherySenderLog(
    'iOS CTA tapped: ${action.slot} button_id=${action.actionId} '
    '(${action.title}) → ${action.url}',
    tag: 'Push|cta',
  );
  final handler = _meSendNotificationActionHandler;
  if (handler == null) {
    _pendingNotificationAction = (action: action, data: data);
    return;
  }
  handler(action, data);
}

Future<void> _registerIosNotificationCategories() async {
  try {
    final count = await _iosNotificationsChannel
        .invokeMethod<int>(
          'registerNotificationCategories',
          [for (final c in meSendDashboardNotificationCategories) c.toMap()],
        )
        .timeout(const Duration(seconds: 5));
    meherySenderLog(
      'iOS notification categories registered: $count',
      tag: 'Push',
    );
  } catch (error) {
    meherySenderLog(
      'iOS notification categories not registered: $error',
      tag: 'Push',
    );
  }
}

/// FlutterFire [FirebaseOptions] stored in the **current** isolate via
/// [configureMeSendFirebaseBackgroundInit] (typically [main] only).
///
/// Statics are **not** shared with the FCM background isolate. Pass
/// [FirebaseOptions] into [meSendHandleBackgroundRemoteMessage] from a host
/// top-level handler — see README §2.3.
FirebaseOptions? _meSendFirebaseBackgroundOptions;

/// [FirebaseOptions] stored by [configureMeSendFirebaseBackgroundInit] in this
/// isolate (for tests / main-isolate use only).
FirebaseOptions? get meSendConfiguredFirebaseBackgroundOptions =>
    _meSendFirebaseBackgroundOptions;

/// Stores [FirebaseOptions] in the **current** isolate.
///
/// Calling this in [main] does **not** configure the FCM background isolate.
/// Use [meSendHandleBackgroundRemoteMessage] from a host top-level handler.
void configureMeSendFirebaseBackgroundInit({
  required FirebaseOptions options,
}) {
  _meSendFirebaseBackgroundOptions = options;
}

/// Handles an FCM message in a **background isolate**.
///
/// Call from a host `@pragma('vm:entry-point')` top-level function so
/// [FirebaseOptions] are resolved **inside** the background isolate:
///
/// ```dart
/// @pragma('vm:entry-point')
/// Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
///   await meSendHandleBackgroundRemoteMessage(
///     message,
///     options: DefaultFirebaseOptions.currentPlatform,
///   );
/// }
/// ```
///
/// In [main]:
/// ```dart
/// FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
/// ```
Future<void> meSendHandleBackgroundRemoteMessage(
  RemoteMessage message, {
  required FirebaseOptions options,
}) async {
  final ready =
      await MeSendPushNotificationDisplay.ensureFirebaseInitializedForBackground(
    options: options,
  );
  if (!ready) {
    return;
  }
  meherySenderLog('SDK background handler invoked', tag: 'Push|background');
  MeSendPushNotificationDisplay.logPayload(message, 'background');
  await MeSendPushNotificationDisplay.handleRemoteMessage(
    message,
    source: 'background',
  );
}

/// @nodoc
@visibleForTesting
FirebaseOptions? get meSendFirebaseBackgroundOptionsForTest =>
    _meSendFirebaseBackgroundOptions;

/// @nodoc
@visibleForTesting
bool get meSendFirebaseListenersAttachedForTest =>
    MeSendPushNotificationDisplay.listenersAttachedForTest;

/// @nodoc
@visibleForTesting
void resetMeSendFirebaseListenersForTest() {
  MeSendPushNotificationDisplay.resetListenersForTest();
}

/// @nodoc
@visibleForTesting
void resetMeSendFirebaseBackgroundInitForTest() {
  _meSendFirebaseBackgroundOptions = null;
}

/// Parsed MeSend FCM **data** payload (no notification block required).
class MeSendDataPushPayload {
  const MeSendDataPushPayload({
    this.id,
    this.type,
    this.category,
    this.title,
    this.body,
    this.imageUrl,
    this.clickToken,
    this.actions = const <MeSendPushAction>[],
    this.rawData = const {},
  });

  /// Android renders at most three notification actions.
  static const int _maxActions = 3;

  final String? id;
  final String? type;
  final String? category;
  final String? title;
  final String? body;
  final String? imageUrl;
  final String? clickToken;
  final List<MeSendPushAction> actions;
  final Map<String, dynamic> rawData;

  factory MeSendDataPushPayload.fromRemoteMessage(RemoteMessage message) {
    final data = message.data;
    final notification = message.notification;

    return MeSendDataPushPayload(
      id: _stringOrNull(data['id']),
      type: _stringOrNull(data['type']),
      category: _stringOrNull(data['category']),
      title: _firstNonEmpty([
        notification?.title,
        data['title'],
        data['message1'],
      ]),
      body: _firstNonEmpty([
        notification?.body,
        data['body'],
        data['message'],
        data['message2'],
      ]),
      imageUrl: _firstNonEmpty([
        _extractPreferredImageUrl(data),
        data['imageUrl'],
        data['image'],
        notification?.android?.imageUrl,
        notification?.apple?.imageUrl,
      ]),
      clickToken: _stringOrNull(data['click_token']),
      actions: _parseActions(data),
      rawData: Map<String, dynamic>.from(data),
    );
  }

  static List<MeSendPushAction> _parseActions(Map<String, dynamic> data) {
    final actions = <MeSendPushAction>[];
    for (var slot = 1; slot <= _maxActions; slot++) {
      final title = _stringOrNull(data['title$slot']);
      if (title == null) {
        continue;
      }
      actions.add(
        MeSendPushAction(
          slot: 'action$slot',
          title: title,
          actionId: _stringOrNull(data['action$slot']) ??
              _stringOrNull(data['button_id$slot']),
          url: _stringOrNull(data['url$slot']),
        ),
      );
    }
    return actions;
  }

  bool get hasDisplayableContent =>
      (title != null && title!.isNotEmpty) ||
      (body != null && body!.isNotEmpty);

  /// Whether this push should appear in the system tray (vs in-app only).
  bool get shouldShowTrayNotification {
    if (!hasDisplayableContent) {
      return false;
    }

    final normalizedType = (type ?? 'notification').toLowerCase();
    const inAppOnlyTypes = <String>{
      'roadblock',
      'roadblock-image',
      'banner',
      'pip',
      'tooltip',
      'in_app',
      'in-app',
    };

    for (final inAppType in inAppOnlyTypes) {
      if (normalizedType.contains(inAppType)) {
        return false;
      }
    }

    return normalizedType.isEmpty ||
        normalizedType == 'notification' ||
        normalizedType == 'default' ||
        normalizedType == 'push';
  }

  String get displayTitle =>
      (title != null && title!.isNotEmpty) ? title! : 'Notification';

  String get displayBody =>
      (body != null && body!.isNotEmpty) ? body! : displayTitle;

  String get androidChannelId {
    final cat = category?.trim();
    if (cat == null || cat.isEmpty) {
      return 'mesend_default';
    }
    return 'mesend_${cat.toLowerCase()}';
  }

  static String? _stringOrNull(dynamic value) {
    if (value == null) {
      return null;
    }
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  static String? _firstNonEmpty(List<dynamic> values) {
    for (final value in values) {
      final text = _stringOrNull(value);
      if (text != null) {
        return text;
      }
    }
    return null;
  }

  static String? _extractPreferredImageUrl(Map<String, dynamic> data) {
    final direct = _firstNonEmpty([
      data['imageUrl'],
      data['image_url'],
      data['image'],
      data['imageURL'],
    ]);
    if (direct != null) {
      return direct;
    }

    final imageUrls = data['imageUrls'] ?? data['image_urls'];
    if (imageUrls is List && imageUrls.isNotEmpty) {
      return _stringOrNull(imageUrls.first);
    }
    if (imageUrls is String && imageUrls.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(imageUrls);
        if (decoded is List && decoded.isNotEmpty) {
          return _stringOrNull(decoded.first);
        }
      } catch (_) {
        return imageUrls.trim();
      }
    }
    return null;
  }
}

/// Displays tray notifications for FCM messages (notification or data-only).
class MeSendPushNotificationDisplay {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  static bool _initialized = false;
  static bool _backgroundTrayReady = false;
  static bool _listenersAttached = false;
  static final Set<String> _androidChannelsCreated = <String>{};

  /// When true, Dart does not post an Android tray notification.
  /// Use this if the host already displays FCM from a native
  /// `FirebaseMessagingService` (otherwise testers see the same push twice).
  static bool skipAndroidTrayDisplay = false;

  /// When `true`, iOS tray display is left to APNs + NSE + host `AppDelegate`
  /// (same as mehery_admin). Dart does not schedule flutter_local_notifications.
  static bool skipIosTrayDisplay = false;

  /// Attaches FCM foreground listeners.
  ///
  /// Called automatically by [ensureInitialized]. Host apps should **not** call
  /// this directly — use [ensureInitialized] after [Firebase.initializeApp]
  /// so foreground push is handled exactly once.
  @Deprecated(
    'FCM listeners attach automatically via '
    'MeSendPushNotificationDisplay.ensureInitialized().',
  )
  static void attachFirebaseListeners() {
    _attachFirebaseListenersOnce();
  }

  static void _attachFirebaseListenersOnce() {
    if (_listenersAttached) {
      meherySenderLog('Firebase listeners already attached', tag: 'Push');
      return;
    }
    _listenersAttached = true;

    meherySenderLog('Attaching Firebase listeners (onMessage)', tag: 'Push');

    FirebaseMessaging.onMessage.listen((RemoteMessage message) async {
      meherySenderLog('onMessage received in Dart', tag: 'Push|foreground');
      logPayload(message, 'foreground');
      try {
        await handleRemoteMessage(message, source: 'foreground');
      } catch (error, stackTrace) {
        meherySenderLog('handle failed: $error', tag: 'Push|foreground');
        meherySenderLog('$stackTrace', tag: 'Push|foreground');
      }
    });

    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      meherySenderLog('onMessageOpenedApp', tag: 'Push|opened_from_background');
      logPayload(message, 'opened_from_background');
      _dispatchNotificationOpen(message);
    });

    FirebaseMessaging.instance.getInitialMessage().then((RemoteMessage? message) {
      if (message != null) {
        meherySenderLog('getInitialMessage', tag: 'Push|opened_from_terminated');
        logPayload(message, 'opened_from_terminated');
        _dispatchNotificationOpen(message);
      }
    });
  }

  /// Initializes Firebase in a background isolate when needed.
  ///
  /// Pass [options] from your generated `firebase_options.dart` (evaluated inside
  /// the background handler). [configureMeSendFirebaseBackgroundInit] in [main]
  /// alone is not sufficient — statics are not shared across isolates.
  static Future<bool> ensureFirebaseInitializedForBackground({
    FirebaseOptions? options,
  }) async {
    WidgetsFlutterBinding.ensureInitialized();
    if (Firebase.apps.isNotEmpty) {
      return true;
    }
    final resolved = options ?? _meSendFirebaseBackgroundOptions;
    if (resolved == null) {
      meherySenderLog(
        'Firebase init skipped — pass options to meSendHandleBackgroundRemoteMessage('
        'message, options: DefaultFirebaseOptions.currentPlatform) from a host '
        '@pragma(\'vm:entry-point\') top-level handler. '
        'configureMeSendFirebaseBackgroundInit in main() does not apply to the '
        'background isolate. See README §2.3.',
        tag: 'Push|background',
      );
      return false;
    }
    await Firebase.initializeApp(options: resolved);
    return true;
  }

  static void logPayload(RemoteMessage message, String source) {
    try {
      final payload = <String, dynamic>{
        'messageId': message.messageId,
        'from': message.from,
        'sentTime': message.sentTime?.toIso8601String(),
        'ttl': message.ttl,
        'collapseKey': message.collapseKey,
        'data': message.data,
      };
      final notification = message.notification;
      if (notification != null) {
        payload['notification'] = <String, dynamic>{
          'title': notification.title,
          'body': notification.body,
        };
      }
      meherySenderLog(
        'payload:\n${const JsonEncoder.withIndent('  ').convert(payload)}',
        tag: 'Push|$source',
      );
    } catch (error, stackTrace) {
      meherySenderLog('failed to log payload: $error', tag: 'Push|$source');
      meherySenderLog('$stackTrace', tag: 'Push|$source');
    }
  }

  /// Initializes local notifications and attaches FCM foreground listeners.
  ///
  /// Call once in [main] after [Firebase.initializeApp]. This is the single
  /// SDK entry point for foreground push handling — host apps must not call
  /// [attachFirebaseListeners] separately.
  ///
  /// For the FCM **background** isolate, the SDK uses [ensureTrayDisplayReady]
  /// instead (no permission prompt, no FCM listener attachment).
  ///
  /// Set [iosNotificationActions] to show dashboard CTA buttons on iOS: the SDK
  /// registers [meSendDashboardNotificationCategories] and handles button taps
  /// (CTA track + URL). Leave it `false` if the host app's `AppDelegate`
  /// already registers categories and handles taps natively.
  static Future<void> ensureInitialized({
    bool iosNotificationActions = false,
  }) async {
    await ensureTrayDisplayReady(background: false);
    if (iosNotificationActions && Platform.isIOS) {
      _iosNotificationActionsEnabled = true;
      await _registerIosNotificationCategories();
    }
    _attachFirebaseListenersOnce();
    _initialized = true;
  }

  /// Initializes [FlutterLocalNotificationsPlugin] for tray display.
  ///
  /// When [background] is `true` (FCM background isolate), skips Android
  /// [requestNotificationsPermission] — there is no [Activity] context and the
  /// call throws. Permission should be requested in [main] / foreground only.
  @visibleForTesting
  static Future<void> ensureTrayDisplayReady({bool background = false}) async {
    if (background) {
      if (_backgroundTrayReady) {
        return;
      }
    } else if (_initialized) {
      return;
    }

    if (!background && Platform.isIOS) {
      // When skipIosTrayDisplay, native showCarouselPush supplies images; suppress
      // bare FCM/APNs banners (no mutable-content on this app → no NSE attachments).
      final presentAlert = !skipIosTrayDisplay;
      await FirebaseMessaging.instance
          .setForegroundNotificationPresentationOptions(
        alert: presentAlert,
        badge: true,
        sound: true,
      );
    }

    const androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    final iosSettings = DarwinInitializationSettings(
      notificationCategories: [
        for (final c in meSendDashboardNotificationCategories)
          DarwinNotificationCategory(c.id),
      ],
    );
    await _plugin.initialize(
      settings: InitializationSettings(
        android: androidSettings,
        iOS: iosSettings,
      ),
      onDidReceiveNotificationResponse: _onNotificationResponse,
    );

    if (Platform.isAndroid && !background) {
      await _plugin
          .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    }

    if (background) {
      _backgroundTrayReady = true;
      return;
    }

    try {
      final launch = await _plugin.getNotificationAppLaunchDetails();
      final response = launch?.notificationResponse;
      if (launch?.didNotificationLaunchApp == true && response != null) {
        _onNotificationResponse(response);
      }
    } catch (error) {
      meherySenderLog(
        'launch notification details skipped: $error',
        tag: 'Push',
      );
    }
  }

  /// Handles [RemoteMessage] in foreground, background, or terminated flows.
  static Future<void> handleRemoteMessage(
    RemoteMessage message, {
    required String source,
  }) async {
    final payload = MeSendDataPushPayload.fromRemoteMessage(message);

    meherySenderLog(
      'data-only parsed → type=${payload.type}, category=${payload.category}, '
      'title=${payload.title}, body=${payload.body}, '
      'showTray=${payload.shouldShowTrayNotification}',
      tag: 'Push|$source',
    );

    if (!payload.shouldShowTrayNotification) {
      meherySenderLog(
        'skip tray (in-app type or empty): ${payload.type}',
        tag: 'Push|$source',
      );
      return;
    }

    if (Platform.isAndroid && skipAndroidTrayDisplay) {
      meherySenderLog(
        'skip tray on Android — host native FCM service displays',
        tag: 'Push|$source',
      );
      return;
    }

    if (Platform.isIOS && skipIosTrayDisplay) {
      final imageCount = meSendParseCarouselImageUrls(payload.rawData).length;
      if (imageCount >= 1) {
        meherySenderLog(
          'iOS $source rich push ($imageCount image(s)) — native tray '
          '(mehery_admin uses NSE+mutable-content; demo app uses native download)',
          tag: 'Push|$source',
        );
        if (await _tryShowIosCarouselTray(payload, source)) {
          return;
        }
      }
      meherySenderLog(
        'skip flutter tray on iOS $source — no downloadable images',
        tag: 'Push|$source',
      );
      return;
    }

    // Always post our expandable Big Text tray. The system compact shade
    // has no ▼ and hides the full body.

    if (Platform.isAndroid &&
        await _tryShowAndroidCarouselTray(payload, source)) {
      return;
    }

    if (Platform.isIOS &&
        source != 'foreground' &&
        await _tryShowIosCarouselTray(payload, source)) {
      return;
    }

    await _showTrayNotification(message, payload, source);
  }

  static Future<bool> _tryShowIosCarouselTray(
    MeSendDataPushPayload payload,
    String source,
  ) async {
    final images = meSendParseCarouselImageUrls(payload.rawData);
    if (images.isEmpty) {
      meherySenderLog(
        'iOS native carousel skipped — parsed 0 image(s), '
        'keys=${payload.rawData.keys.toList()}',
        tag: 'Push|$source',
      );
      return false;
    }
    try {
      // Keep dashboard category (PAY_NOW_CATEGORY, etc.) like mehery_admin NSE — content
      // extension Info.plist lists those categories for the expanded carousel.
      final rawCategory = payload.category?.trim() ?? '';
      final category = rawCategory.isNotEmpty &&
              meSendDashboardNotificationCategories
                  .any((c) => c.id == rawCategory)
          ? rawCategory
          : meSendIosCarouselNotificationCategory;
      final userInfo = <String, dynamic>{
        for (final entry in payload.rawData.entries)
          entry.key: _stringifyNotificationUserInfoValue(entry.value),
        'mesend_carousel_urls': images,
        'images': images,
      };
      await _iosNotificationsChannel.invokeMethod<void>(
        'showCarouselPush',
        <String, dynamic>{
          'title': payload.displayTitle,
          'body': payload.displayBody,
          'images': images,
          'category': category,
          'messageId': payload.id ?? payload.rawData['message_id']?.toString(),
          'userInfo': userInfo,
        },
      );
      meherySenderLog(
        'native iOS carousel tray (${images.length} images): ${payload.displayTitle}',
        tag: 'Push|$source',
      );
      return true;
    } catch (error) {
      meherySenderLog(
        'native iOS carousel tray failed, falling back to standard tray: $error',
        tag: 'Push|$source',
      );
      return false;
    }
  }

  static Future<bool> _tryShowAndroidCarouselTray(
    MeSendDataPushPayload payload,
    String source,
  ) async {
    final images = meSendParseCarouselImageUrls(payload.rawData);
    if (images.isEmpty) {
      return false;
    }
    try {
      await _ensureAndroidChannel(payload.androidChannelId, payload.category);
      final data = <String, String>{
        for (final entry in payload.rawData.entries)
          entry.key: entry.value?.toString() ?? '',
      };
      final openUrl = meSendResolveNotificationOpenUrl(payload.rawData).trim();
      await _androidNativeChannel.invokeMethod<void>(
        'showCarouselPush',
        <String, dynamic>{
          'title': payload.displayTitle,
          'body': payload.displayBody,
          'clickToken': payload.clickToken,
          'images': images,
          if (openUrl.isNotEmpty) 'clickUrl': openUrl,
          'channelId': payload.androidChannelId,
          'data': data,
        },
      );
      meherySenderLog(
        'native carousel tray (${images.length} images): ${payload.displayTitle}',
        tag: 'Push|$source',
      );
      return true;
    } catch (error) {
      meherySenderLog(
        'native carousel tray failed, falling back to standard tray: $error',
        tag: 'Push|$source',
      );
      return false;
    }
  }

  static Future<void> _showTrayNotification(
    RemoteMessage message,
    MeSendDataPushPayload payload,
    String source,
  ) async {
    final background = source == 'background';
    await ensureTrayDisplayReady(background: background);
    if (!background) {
      _initialized = true;
    }

    if (Platform.isAndroid) {
      await _ensureAndroidChannel(payload.androidChannelId, payload.category);
    }

    final notificationId = _notificationIdFor(message, payload);
    final androidImage = await _downloadAndroidImageBytes(payload);

    final imageBitmap = androidImage == null
        ? null
        : ByteArrayAndroidBitmap(androidImage);
    final androidDetails = AndroidNotificationDetails(
      payload.androidChannelId,
      _channelName(payload.category),
      channelDescription: 'MeSend push notifications',
      importance: Importance.high,
      priority: Priority.high,
      styleInformation: imageBitmap == null
          ? BigTextStyleInformation(
              payload.displayBody,
              contentTitle: payload.displayTitle,
            )
          : BigPictureStyleInformation(
              imageBitmap,
              contentTitle: payload.displayTitle,
              summaryText: payload.displayBody,
              hideExpandedLargeIcon: true,
            ),
      largeIcon: imageBitmap,
      actions: _buildAndroidActions(payload),
    );
    final iosDetails = Platform.isIOS
        ? await _buildIosNotificationDetails(payload)
        : const DarwinNotificationDetails(
            presentAlert: true,
            presentBadge: true,
            presentSound: true,
          );

    final trayPayload = Map<String, dynamic>.from(payload.rawData);
    final carouselUrls = meSendParseCarouselImageUrls(payload.rawData);
    if (carouselUrls.length > 1) {
      trayPayload['mesend_carousel_urls'] = carouselUrls;
    }

    await _plugin.show(
      id: notificationId,
      title: payload.displayTitle,
      body: payload.displayBody,
      notificationDetails: NotificationDetails(
        android: androidDetails,
        iOS: iosDetails,
      ),
      payload: trayPayload.isEmpty ? null : jsonEncode(trayPayload),
    );

    meherySenderLog(
      'tray notification shown (data-only=${message.notification == null}, '
      'buttons=${payload.actions.length}): ${payload.displayTitle}',
      tag: 'Push|$source',
    );
  }

  static List<AndroidNotificationAction>? _buildAndroidActions(
    MeSendDataPushPayload payload,
  ) {
    if (payload.actions.isEmpty) {
      return null;
    }
    return payload.actions
        .map(
          (action) => AndroidNotificationAction(
            action.slot,
            action.title,
            // CTAs open a URL, so the tap must reach the main isolate rather
            // than onDidReceiveBackgroundNotificationResponse.
            showsUserInterface: true,
          ),
        )
        .toList(growable: false);
  }

  /// Routes tray CTA button taps to the handler registered by the SDK core.
  ///
  /// Body taps attribute `app_open`. Action buttons keep the CTA path.
  static void _onNotificationResponse(NotificationResponse response) {
    final actionId = response.actionId;
    if (actionId == null || actionId.isEmpty) {
      final data = _decodeResponsePayload(response.payload);
      _dispatchOpenedPayload(data);
      final openUrl = meSendResolveNotificationOpenUrl(data).trim();
      if (openUrl.isNotEmpty) {
        unawaited(meSendOpenNotificationClickUrl(openUrl));
      }
      return;
    }

    final handler = _meSendNotificationActionHandler;
    if (handler == null) {
      meherySenderLog(
        'CTA $actionId tapped but no action handler registered',
        tag: 'Push|cta',
      );
      return;
    }

    final data = _decodeResponsePayload(response.payload);
    for (final action in MeSendDataPushPayload._parseActions(data)) {
      if (action.slot != actionId && action.actionId != actionId) {
        continue;
      }
      meherySenderLog(
        'CTA tapped: ${action.slot} button_id=${action.actionId} '
        '(${action.title}) → ${action.url}',
        tag: 'Push|cta',
      );
      handler(action, data);
      return;
    }

    meherySenderLog(
      'CTA $actionId tapped but not found in payload',
      tag: 'Push|cta',
    );
  }

  static Map<String, dynamic> _decodeResponsePayload(String? payload) {
    if (payload == null || payload.isEmpty) {
      return <String, dynamic>{};
    }
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (error) {
      meherySenderLog('failed to decode CTA payload: $error', tag: 'Push|cta');
    }
    return <String, dynamic>{};
  }

  static Future<DarwinNotificationDetails> _buildIosNotificationDetails(
    MeSendDataPushPayload payload,
  ) async {
    final carousel = meSendParseCarouselImageUrls(payload.rawData);
    final attachments = await _downloadIosNotificationAttachments(payload);
    final rawCategory = payload.category?.trim() ?? '';
    final category = carousel.length > 1
        ? meSendIosCarouselNotificationCategory
        : (rawCategory.isNotEmpty ? rawCategory : null);
    return DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
      attachments: attachments.isEmpty ? null : attachments,
      categoryIdentifier:
          category != null && category.isNotEmpty ? category : null,
      threadIdentifier: 'mesend_push',
    );
  }

  static Future<List<DarwinNotificationAttachment>>
      _downloadIosNotificationAttachments(
    MeSendDataPushPayload payload,
  ) async {
    final carousel = meSendParseCarouselImageUrls(payload.rawData);
    final candidates = carousel.isNotEmpty
        ? carousel
        : <String>[
            if (payload.imageUrl != null && payload.imageUrl!.trim().isNotEmpty)
              payload.imageUrl!.trim(),
          ];

    // iOS shows one rich thumbnail; carousel slides use the content extension.
    final attachCount = math.min(candidates.length, 3);
    final attachments = <DarwinNotificationAttachment>[];
    for (var index = 0; index < attachCount; index++) {
      final url = candidates[index];
      try {
        final response = await http.get(Uri.parse(url));
        if (response.statusCode < 200 || response.statusCode >= 300) {
          continue;
        }
        if (response.bodyBytes.isEmpty) {
          continue;
        }
        final ext = _fileExtensionForImageUrl(url);
        final file = File(
          '${Directory.systemTemp.path}/mesend_push_${DateTime.now().millisecondsSinceEpoch}_$index$ext',
        );
        await file.writeAsBytes(response.bodyBytes, flush: true);
        attachments.add(
          DarwinNotificationAttachment(
            file.path,
            identifier: '$index',
          ),
        );
      } catch (error) {
        meherySenderLog('iOS image download failed: $error', tag: 'Push|image');
      }
    }
    return attachments;
  }

  static String _fileExtensionForImageUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (path.endsWith('.png')) {
      return '.png';
    }
    if (path.endsWith('.webp')) {
      return '.webp';
    }
    if (path.endsWith('.gif')) {
      return '.gif';
    }
    return '.jpg';
  }

  static Future<Uint8List?> _downloadAndroidImageBytes(
    MeSendDataPushPayload payload,
  ) async {
    if (!Platform.isAndroid) {
      return null;
    }

    final imageUrl = payload.imageUrl?.trim();
    if (imageUrl == null || imageUrl.isEmpty) {
      return null;
    }

    meherySenderLog('image candidate: $imageUrl', tag: 'Push|image');
    try {
      final response = await http.get(Uri.parse(imageUrl));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        meherySenderLog(
          'image download HTTP ${response.statusCode}',
          tag: 'Push|image',
        );
        return null;
      }
      if (response.bodyBytes.isEmpty) {
        return null;
      }
      return response.bodyBytes;
    } catch (error) {
      meherySenderLog('image download failed: $error', tag: 'Push|image');
      return null;
    }
  }

  static Future<void> _ensureAndroidChannel(
    String channelId,
    String? category,
  ) async {
    if (!Platform.isAndroid || _androidChannelsCreated.contains(channelId)) {
      return;
    }

    final channel = AndroidNotificationChannel(
      channelId,
      _channelName(category),
      description: 'MeSend push notifications',
      importance: Importance.high,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(channel);
    _androidChannelsCreated.add(channelId);
  }

  static String _channelName(String? category) {
    final cat = category?.trim();
    if (cat == null || cat.isEmpty) {
      return 'Push Notifications';
    }
    return 'Push · ${cat[0].toUpperCase()}${cat.substring(1)}';
  }

  static int _notificationIdFor(
    RemoteMessage message,
    MeSendDataPushPayload payload,
  ) {
    final seed = payload.id ?? message.messageId ?? payload.displayTitle;
    return seed.hashCode.abs() % (1 << 31);
  }

  /// @nodoc
  @visibleForTesting
  static bool get listenersAttachedForTest => _listenersAttached;

  /// @nodoc
  @visibleForTesting
  static void resetListenersForTest() {
    _listenersAttached = false;
  }

  /// @nodoc
  @visibleForTesting
  static void resetTrayDisplayForTest() {
    _initialized = false;
    _backgroundTrayReady = false;
  }

  /// @nodoc
  @visibleForTesting
  static void markListenersAttachedForTest() {
    _listenersAttached = true;
  }
}

/// Backward-compatible alias used during SDK init.
typedef MeSendForegroundNotifications = MeSendPushNotificationDisplay;
